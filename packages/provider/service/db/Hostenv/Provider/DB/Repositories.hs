module Hostenv.Provider.DB.Repositories
  ( Consumer(..), Project, ProjectSource(..), Location(..), Capability(..), Grant
  , registrationState, recordedProposal, saveRegistration, registerProject, changeProjectSource, retireProject, grantAccess, withdrawAccess ) where

import Control.Monad (forM_, unless, void, when)
import Control.Monad.Trans.Except (throwE)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text qualified as T
import Database.PostgreSQL.Simple (Only(..),execute,(:.)(..))
import Hostenv.Provider.DB.Internal.Access
import Hostenv.Provider.DB.Internal.Connection
import Hostenv.Provider.DB.Internal.Service (ProjectRow)
import Hostenv.Provider.DB.Internal.Inputs (administrator,providerLock)
import Hostenv.Provider.DB.Internal.Transaction
import Hostenv.Provider.DB.Internal.Types

data Consumer = ProviderConsumer | ProjectConsumer Project
data Location = Location {host :: Text, external :: Int64, path :: Text}
data ProjectSource = ProjectSource {location :: Location, branch :: Text, cloneUrl :: Text}
data Capability = ReadAccess | Publish | Hooks deriving Eq

consumerId :: Provider -> Consumer -> Tx ConsumerId
consumerId p ProviderConsumer =
  fromOnly <$> one "SELECT consumer_id FROM repository.configuration WHERE provider_id=?" (Only p)
consumerId p (ProjectConsumer project) =
  fromOnly <$> one "SELECT c.id FROM repository.consumers c JOIN repository.projects pr \
    \ON (pr.provider_id,pr.id)=(c.provider_id,c.project_id) WHERE c.provider_id=? AND c.project_id=? AND pr.retired_at IS NULL" (p,project)

registerProject :: Database -> Login -> Text -> Text -> Text -> ProjectSource -> IO (Either Problem Project)
registerProject db login org name input source = runWrite db "Register project" $ do
  p <- providerLock
  register False p login org name input source

register :: Bool -> Provider -> Login -> Text -> Text -> Text -> ProjectSource -> Tx Project
register retryRegistration p login org name input source = do
  origin <- issuer source.location.host
  repo <- repository origin (T.pack (show source.location.external))
  (who,_) <- administrator p login
  existing <- rows "SELECT id,organisation,name FROM repository.projects WHERE provider_id=? AND flake_input=? \
                    \AND retired_at IS NULL FOR UPDATE" (p,input)
  project <- case existing of
    [] -> do
      -- A private pin can need read access before its first webhook.
      -- Only adopt the review for this input and this immutable repository.
      reviewed <- rows "UPDATE repository.projects r SET organisation=?,name=?,flake_input=? \
        \FROM repository.consumers c JOIN repository.reviewed_projects k ON (k.provider_id,k.consumer_id)=(c.provider_id,c.id) \
        \WHERE (r.provider_id,r.id)=(c.provider_id,c.project_id) AND (k.provider_id,k.input_name,k.repository_id)=(?,?,?) \
        \AND r.retired_at IS NULL AND r.flake_input IS NULL RETURNING r.id" (org,name,input,p,input,repo)
      case reviewed of
        [Only project] -> pure project
        [] -> do
          Only project <- one "INSERT INTO repository.projects(provider_id,organisation,name,flake_input) VALUES (?,?,?,?) RETURNING id"
            (p,org,name,input)
          change "INSERT INTO repository.consumers(provider_id,kind,project_id) VALUES (?,'project',?)" (p,project)
          pure project
        _ -> throwE Conflict
    [(project,oldOrg,oldName)] | (org,name) == (oldOrg,oldName) -> do
      consumer <- consumerId p (ProjectConsumer project)
      -- A rejected webhook leaves the first registration for repair.
      -- The administrator may correct its branch before enabling the
      -- hook. Preserve the same GitLab repository and project identity.
      Only same <- one "SELECT EXISTS (SELECT FROM repository.sources s WHERE s.provider_id=? AND s.consumer_id=? \
        \AND s.repository_id=? AND s.clone_url=? AND s.valid_until IS NULL AND (s.branch=? OR (? AND NOT EXISTS \
        \(SELECT FROM repository.subscriptions x WHERE (x.provider_id,x.consumer_id)=(s.provider_id,s.consumer_id) AND x.valid_until IS NULL) \
        \AND NOT EXISTS (SELECT FROM repository.projects r JOIN deployment.webhook_events e ON (e.provider_id,e.project_id)=(r.provider_id,r.registration_number) \
        \WHERE r.provider_id=s.provider_id AND r.id=?))))" (p,consumer,repo,source.cloneUrl,source.branch,retryRegistration,project)
      unless same (throwE Conflict)
      pure project
    _ -> throwE Conflict
  saveSource p project who login origin repo source
  pure project

changeProjectSource :: Database -> Login -> Project -> ProjectSource -> IO (Either Problem ())
changeProjectSource db login project source = runWrite db "Replace project source" $ do
  p <- providerLock
  origin <- issuer source.location.host
  repo <- repository origin (T.pack (show source.location.external))
  (who,_) <- administrator p login
  saveSource p project who login origin repo source

saveSource :: Provider -> Project -> Person -> Login -> Issuer -> Repository -> ProjectSource -> Tx ()
saveSource p project actor login origin repo source = do
  consumer <- consumerId p (ProjectConsumer project)
  revoked <- assign p origin repo source.location.path
  Only same <- one "SELECT EXISTS (SELECT FROM repository.sources s JOIN repository.repository_paths a USING(repository_id) \
    \WHERE s.provider_id=? AND s.consumer_id=? AND s.repository_id=? AND s.branch=? AND s.clone_url=? AND s.valid_until IS NULL \
    \AND a.valid_until IS NULL AND a.valid_from<=s.valid_from)" (p,consumer,repo,source.branch,source.cloneUrl)
  unless same $ do
    closeSource p consumer
    change "INSERT INTO repository.sources(provider_id,consumer_id,repository_id,branch,flake_root,clone_url) VALUES (?,?,?,? ,'.',?)"
      (p,consumer,repo,source.branch,source.cloneUrl)
  change "INSERT INTO repository.hook_owners(provider_id,project_id,user_id) SELECT provider_id,registration_number,? \
      \FROM repository.projects WHERE provider_id=? AND id=? ON CONFLICT (provider_id,project_id) DO UPDATE SET user_id=excluded.user_id"
      (login,p,project)
  forM_ revoked $ \key -> audit p (Just actor) (Permission key True)
  unless same (advance p)

advance :: Provider -> Tx ()
advance p = change "INSERT INTO deployment.change_counters AS c(provider_id,last_number) VALUES (?,1) \
  \ON CONFLICT (provider_id) DO UPDATE SET last_number=c.last_number+1" (Only p)

closeSource :: Provider -> ConsumerId -> Tx ()
closeSource p consumer = do
  queues <- rows "SELECT q.id FROM repository.consumers c JOIN repository.projects r \
    \ON (r.provider_id,r.id)=(c.provider_id,c.project_id) JOIN deployment.webhook_events q \
    \ON (q.provider_id,q.project_id)=(r.provider_id,r.registration_number) WHERE c.provider_id=? AND c.id=? FOR UPDATE OF q" (p,consumer)
  forM_ queues $ \(Only queue) -> do
    -- Never discard a publication or a retry after an external effect.
    pending <- rows "SELECT o.id,EXISTS(SELECT FROM deployment.attempts a WHERE a.provider_id=o.provider_id AND a.operation_id=o.id) \
      \OR EXISTS(SELECT FROM deployment.holds h WHERE h.provider_id=o.provider_id AND h.operation_id=o.id AND h.released_at IS NULL) \
      \FROM deployment.scheduled_checks s JOIN deployment.operations o ON (o.provider_id,o.id)=(s.provider_id,s.operation_id) \
      \WHERE s.provider_id=? AND s.queue_number=? AND o.outcome IS NULL ORDER BY o.id FOR NO KEY UPDATE OF o" (p,queue :: QueueId)
    Only publication <- one "SELECT EXISTS(SELECT FROM deployment.provider_publication WHERE provider_id=? AND event_id=?)" (p,queue)
    when (publication || any snd pending) (throwE Conflict)
    forM_ pending $ \(op,_) -> do
      void $ onConnection $ \c -> execute c "INSERT INTO deployment.delivery_decisions(provider_id,delivery_id,subscription_id,reason) \
        \SELECT provider_id,delivery_id,subscription_id,'Project source withdrawn' FROM deployment.delivery_operations \
        \WHERE provider_id=? AND operation_id=?" (p,op)
      change "UPDATE deployment.operations SET outcome='superseded',completed_at=clock_timestamp() WHERE provider_id=? AND id=? AND outcome IS NULL" (p,op)
      void (event p op Nothing "result")
    change "DELETE FROM deployment.webhook_events WHERE provider_id=? AND id=?" (p,queue)
  onConnection $ \c -> do
    void $ execute c "UPDATE repository.subscriptions SET valid_until=clock_timestamp() WHERE provider_id=? AND consumer_id=? AND valid_until IS NULL" (p,consumer)
    void $ execute c "UPDATE repository.sources SET valid_until=clock_timestamp() WHERE provider_id=? AND consumer_id=? AND valid_until IS NULL" (p,consumer)

retireProject :: Database -> Login -> Project -> IO (Either Problem ())
retireProject db login project = runWrite db "Retire project" $ do
  p <- providerLock
  (actor,_) <- administrator p login
  consumer <- consumerId p (ProjectConsumer project)
  Only number <- one "UPDATE repository.projects SET retired_at=clock_timestamp(),webhook_address=NULL \
    \WHERE provider_id=? AND id=? AND retired_at IS NULL RETURNING registration_number" (p,project)
  closeSource p consumer
  grants <- rows "UPDATE repository.access_grants SET revoked_at=clock_timestamp() WHERE provider_id=? \
    \AND consumer_id=? AND revoked_at IS NULL RETURNING id" (p,consumer)
  onConnection $ \c -> do
    void $ execute c "DELETE FROM repository.hook_owners WHERE provider_id=? AND project_id=?" (p,number :: Registration)
    void $ execute c "DELETE FROM repository.hook_registrations WHERE provider_id=? AND project_id=?" (p,number)
  forM_ grants $ \(Only key) -> audit p (Just actor) (Permission key True)
  advance p

grantAccess :: Database -> Login -> Consumer -> Location -> Capability -> ConnectionId -> IO (Either Problem Grant)
grantAccess db login consumer location capability conn = runWrite db "Grant repository access" $ do
  p <- providerLock
  origin <- issuer location.host
  (actor,account) <- administrator p login
  key <- consumerId p consumer
  matches <- rows "SELECT r.id,rp.id FROM repository.repositories r JOIN repository.repository_paths rp ON rp.repository_id=r.id \
    \JOIN identity.accounts a ON a.issuer_id=r.issuer_id JOIN identity.connections c ON c.account_id=a.id \
    \JOIN identity.connection_periods k ON k.connection_id=c.id WHERE r.issuer_id=? AND r.external_repository_id=? \
    \AND rp.path=? AND rp.valid_until IS NULL AND a.id=? AND c.id=? AND k.revoked_at IS NULL FOR SHARE OF rp,c,k"
    (origin,show location.external,location.path,account,conn)
  (repo,assignment) <- case matches of
    [pair] -> pure pair
    _ -> throwE Denied
  let value = case capability of ReadAccess -> "read"; Publish -> "publish"; Hooks -> "hooks"
  added <- rows "INSERT INTO repository.access_grants(provider_id,consumer_id,repository_id,approved_path_id,connection_id,capability,granted_by) \
    \VALUES (?,?,?,?,?,?,?) ON CONFLICT (provider_id,consumer_id,repository_id,capability) WHERE revoked_at IS NULL DO NOTHING RETURNING id"
    (p,key,repo :: Repository,assignment :: Assignment,conn,value :: Text,actor)
  case added of
    [Only grant] -> audit p (Just actor) (Permission grant False) >> pure grant
    _ -> throwE Conflict

withdrawAccess :: Database -> Login -> Grant -> IO (Either Problem ())
withdrawAccess db login grant = runWrite db "Withdraw repository access" $ do
  p <- providerLock
  (actor,_) <- administrator p login
  removed <- rows "UPDATE repository.access_grants SET revoked_at=clock_timestamp() WHERE provider_id=? AND id=? \
                  \AND revoked_at IS NULL RETURNING id" (p,grant)
  unless (removed == [Only grant]) (throwE Stale)
  audit p (Just actor) (Permission grant True)

registrationState :: Database -> Text -> Text -> Text -> Location -> IO (Either Problem (Maybe Text,Bool,Bool))
registrationState db org name input loc = readSnapshot db "Check project registration" $
  one "SELECT (SELECT flake_input FROM public.projects WHERE provider_id=c.provider_id AND git_host=? AND repo_id=?), \
    \EXISTS (SELECT FROM public.projects WHERE provider_id=c.provider_id AND ((org,project)=(?,?) OR flake_input=?) \
    \AND (git_host,repo_id)<>(?,?)), EXISTS (SELECT FROM deployment.provider_publication b \
    \JOIN deployment.webhook_events e ON (b.provider_id,b.event_id)=(e.provider_id,e.id) \
    \JOIN public.projects r ON (e.provider_id,e.project_id)=(r.provider_id,r.id) \
    \WHERE b.provider_id=c.provider_id AND (r.flake_input<>? OR b.generation<>0 OR b.deploy_commit IS NOT NULL)) \
    \FROM repository.configuration c" (loc.host,loc.external,org,name,input,loc.host,loc.external,input)

recordedProposal :: Database -> Text -> IO (Either Problem Bool)
recordedProposal db proposal = readSnapshot db "Check outstanding publication" $
  fromOnly <$> one "SELECT EXISTS(SELECT FROM deployment.provider_publication JOIN repository.configuration USING(provider_id) \
    \WHERE proposed_commit=?)" (Only proposal)

-- Revalidate the reviewed identity after GitLab replies. Lock the hook
-- before checking the queue so a concurrent delivery cannot be lost.
saveRegistration :: Database -> Login -> Text -> Text -> Text -> ProjectSource -> Text -> Maybe Int64
                 -> IO (Either Problem (ProjectRow,Text))
saveRegistration db login org name input source candidate previous = runWrite db "Save project registration" $ do
  p <- providerLock
  let loc = source.location
  Only taken <- one "SELECT EXISTS(SELECT FROM public.projects WHERE provider_id=? AND git_host=? AND repo_id=? AND flake_input<>?)"
    (p,loc.host,loc.external,input)
  when taken (throwE Conflict)
  project <- case previous of
    Nothing -> register True p login org name input source
    Just old -> do
      (actor,_) <- administrator p login
      registered <- rows "SELECT r.id,r.registration_number FROM repository.projects r JOIN public.projects q \
        \ON (r.provider_id,r.registration_number)=(q.provider_id,q.id) WHERE r.provider_id=? \
        \AND (q.flake_input,q.git_host,q.repo_path,q.repo_id)=(?,?,?,?) FOR UPDATE OF r" (p,input,loc.host,loc.path,old)
      (project,number) <- case registered of [pair] -> pure pair; _ -> throwE Stale
      void $ onConnection $ \c -> execute c "DELETE FROM repository.hook_registrations WHERE provider_id=? AND project_id=?" (p,number :: Registration)
      Only busy <- one "SELECT EXISTS(SELECT FROM deployment.webhook_events WHERE provider_id=? AND project_id=?)" (p,number)
      when busy (throwE Conflict)
      origin <- issuer loc.host
      repo <- repository origin (T.pack (show loc.external))
      saveSource p project actor login origin repo source
      pure project
  Only number <- one "UPDATE repository.projects SET updated_at=now(),webhook_address=CASE WHEN ? THEN ? ELSE coalesce(webhook_address,?) END \
    \WHERE provider_id=? AND id=? RETURNING registration_number" (maybe False (const True) previous,candidate,candidate,p,project)
  row :. Only address <- one "SELECT id,org,project,git_host,repo_id,repo_url,repo_path,flake_input,webhook_address FROM public.projects \
    \WHERE provider_id=? AND id=?" (p,number :: Registration)
  pure (row,address)
