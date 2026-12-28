module Hostenv.Provider.DB.Intake
  ( Endpoint, lookupEndpoint, secret, project, accept
  , encodeForward, decodeForward, forwardMove, acknowledgeSent ) where

import Control.Monad (unless,void)
import Control.Monad.Trans.Except (throwE)
import Data.Aeson qualified as A
import Data.Int (Int64)
import Data.Text (Text)
import Data.UUID.Types qualified as UUID
import Database.PostgreSQL.Simple (Only(..))
import Hostenv.Provider.DB.Deliveries (acknowledgeForward)
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Delivery
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types hiding (Endpoint)

data Endpoint = Endpoint { address :: Text, hook :: Hook, project :: Int64, secret :: Text } deriving Eq

-- Recheck the registration under lock after signature verification. A
-- replacement must never inherit a request signed for the previous hook.
registration :: Text -> Tx (Maybe Endpoint)
registration path = do
  matches <- if path == "provider"
    then rows "SELECT h.hook_id,h.provider_repo_id::bigint,h.secret FROM repository.hook_registrations h \
      \JOIN repository.configuration c USING(provider_id,provider_url) WHERE h.provider_host=c.git_host AND h.hook_id IS NOT NULL FOR SHARE OF h" ()
    else rows "SELECT h.hook_id,p.repo_id,h.secret FROM public.projects p JOIN repository.configuration USING(provider_id) \
      \JOIN repository.hook_registrations h ON (h.provider_id,h.project_id)=(p.provider_id,p.id) \
      \WHERE p.webhook_address=? AND h.hook_id IS NOT NULL FOR SHARE OF h" (Only path)
  pure $ case matches of
    [(h,n,key)] -> Just (Endpoint path h n key)
    _ -> Nothing

lookupEndpoint :: Database -> Text -> IO (Either Problem (Maybe Endpoint))
lookupEndpoint db path = runWrite db "Find webhook" $ do
  Only open <- one "SELECT state<>'closed' FROM local.provider_queue_state FOR SHARE" ()
  unless open (throwE Denied)
  registration path

accept :: Database -> Endpoint -> Push -> IO (Either Problem ())
accept db endpoint push = runWrite db "Accept webhook" $ do
  void (one @() @(Only Text) "SELECT state FROM local.provider_queue_state FOR SHARE" ())
  current <- registration endpoint.address
  unless (current == Just endpoint) (throwE Stale)
  void (acceptDelivery endpoint.hook push)

encodeForward :: Forward -> A.Value
encodeForward (Forward (Provider p) (Move m) (Delivery d) (Hook h) (Push key ref old new)) =
  A.toJSON (p,m,d,h,key,ref,old,new)

decodeForward :: A.Value -> Maybe Forward
decodeForward value = case A.fromJSON value of
  A.Success (p,m,d,h,key,ref,old,new) -> Just (Forward (Provider p) (Move m) (Delivery d) (Hook h) (Push key ref old new))
  A.Error _ -> Nothing

forwardMove :: Forward -> Text
forwardMove (Forward _ (Move m) _ _ _) = UUID.toText m

acknowledgeSent :: Database -> Forward -> IO (Either Problem ())
acknowledgeSent db (Forward p m d _ _) = acknowledgeForward db (Acknowledgement p m d)
