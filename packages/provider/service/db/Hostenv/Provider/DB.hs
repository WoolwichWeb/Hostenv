module Hostenv.Provider.DB
  ( Database, database, installSchema, initialise, bindCheckout
  , Problem(..), Operation, RequestId(..), Login(..), Claim ) where

import Control.Monad (unless,void,when)
import Control.Monad.Trans.Except (throwE)
import Data.Text (Text)
import Database.PostgreSQL.Simple (Only(..),execute)
import Hostenv.Provider.DB.Internal.Access
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types
import Hostenv.Provider.DB.Schema

installSchema :: Database -> IO (Either Problem ())
installSchema db = runWrite db "Install the provider database" install

initialise :: Database -> Text -> Text -> Text -> Text -> IO (Either Problem ())
initialise db url branch host profile = runWrite db "Initialise provider" $ do
  install
  Only existing <- one "SELECT EXISTS (SELECT FROM local.provider_queue_state)" ()
  if existing then do
    bindings <- rows "SELECT provider_url,provider_branch,git_host FROM repository.configuration" ()
    reserved <- rows "SELECT TRUE FROM local.provider_handoff_destination JOIN local.provider_queue_state USING(singleton) WHERE state='closed' AND NOT restored" ()
    unless (bindings == [(url,branch,host)] || (null bindings && reserved == [Only True])) (throwE Conflict)
  else do
    Only restored <- one "SELECT EXISTS (SELECT FROM repository.providers)" ()
    if restored then change "INSERT INTO local.provider_queue_state(state) VALUES ('closed')" ()
    else do
      Only p <- one "INSERT INTO repository.providers(name) VALUES (?) RETURNING id" (Only url)
      Only consumer <- one "INSERT INTO repository.consumers(provider_id,kind) VALUES (?,'provider') RETURNING id" (Only (p :: Provider))
      change "INSERT INTO repository.configuration(provider_id,consumer_id,provider_url,provider_branch,git_host) VALUES (?,?,?,?,?)"
        (p,consumer :: ConsumerId,url,branch,host)
      repo <- issuer host >>= flip repository url
      change "INSERT INTO repository.sources(provider_id,consumer_id,repository_id,branch,flake_root,clone_url) VALUES (?,?,?,? ,'.',?)"
        (p,consumer,repo,branch,url)
      Only owner <- one "INSERT INTO handoff.installations(provider_id,server_name) VALUES (?,?) RETURNING id" (p,profile)
      change "INSERT INTO local.authority(provider_id,installation_id,ownership_epoch) VALUES (?,?,1)" (p,owner :: Installation)
      change "INSERT INTO local.provider_queue_state(state) VALUES ('open')" ()
      change "INSERT INTO local.provider_worker(singleton) VALUES (true)" ()

bindCheckout :: Database -> Text -> FilePath -> IO (Either Problem ())
bindCheckout db binding path = runWrite db "Bind provider checkout" $ do
  void (one @() @(Only Text) "SELECT state FROM local.provider_queue_state FOR SHARE" ())
  void $ onConnection $ \c -> execute c
    "INSERT INTO local.webhook_queue_checkout(installation_id,checkout_path) VALUES (?,?) ON CONFLICT (singleton) DO NOTHING" (binding,path)
  bindings <- rows "SELECT installation_id,checkout_path FROM local.webhook_queue_checkout" ()
  unless (bindings == [(binding,path)]) (throwE Conflict)
  states <- rows "SELECT mode,move_id IS NULL FROM local.authority JOIN repository.configuration USING(provider_id) FOR UPDATE OF authority" ()
  open <- rows "SELECT state FROM local.provider_queue_state" ()
  when (open == [Only ("open" :: Text)] && states == [(("paused" :: Text),True)]) $
    change "UPDATE local.authority a SET mode='active' FROM repository.configuration cfg WHERE cfg.provider_id=a.provider_id \
           \AND a.mode='paused' AND a.move_id IS NULL" ()
