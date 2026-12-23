module Model where

import Cache (Store,Entry)
import Cache qualified
import Data.Aeson (FromJSON,Value)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)
import Hostenv.Provider.Protocol.V1 qualified as V
import Hostenv.Provider.Protocol.V1.Admin qualified as P
import Hostenv.UI.State qualified as A
import Hostenv.UI.State (Comparison(..))
import Miso (Effect)
import Miso.WebSocket qualified as WS
import Miso.DSL (JSVal)
import Miso.String (MisoString)

data Config = Config { origin,base,endpoint :: Text, protocol :: Int, token :: Maybe Text, channel :: Maybe JSVal } deriving Eq
hosted :: Config -> Bool
hosted cfg = not (isJust cfg.token)

data Session = Session
  { service,name,branch,repository,publisher :: Text, account :: Value
  , socketToken,csrf,expiry :: Maybe Text, protocols :: [Int], active :: Bool
  } deriving (Eq,Generic,FromJSON)
data Account = Account { session :: Session, key :: Text, store :: Store } deriving Eq

data Location = Location { path,search,anchor :: Text, route :: Maybe A.Route, params :: A.Query } deriving Eq

home :: Config -> Text
home cfg = if T.null cfg.base then "/" else cfg.base

routeFor :: Config -> Text -> Maybe A.Route
routeFor cfg path = T.stripPrefix cfg.base path >>= \suffix -> lookup suffix
  A.routes

data Screen = Screen { id :: Text, title :: Text, context :: A.Context, task :: A.Page } deriving Eq
data SignIn = SignIn { hosts :: [Text], enabled,denied :: Bool } deriving (Eq,Generic,FromJSON)

-- A decision remains in flight even when navigation changes the inspection.
data Decision = Decision { identifier, page, label :: Text, route :: A.Route, params :: A.Query, fields :: A.Fields } deriving Eq
data Tracking = Tracking
  { id :: Text, stream :: Text, position :: Int, proposed :: Maybe V.Command
  , uncertain,missing,accepted :: Bool } deriving Eq

data Model = Model
  { config :: Config, location :: Location, account :: Maybe Account
  , epoch :: Int, retries :: Int, socket :: Maybe WS.WebSocket
  , accepted,current,refreshing,forceSnapshot :: Bool
  , status,lastContact,savedAt :: Text, login,retry,storageReady,storageError :: Bool
  , entry :: Entry, duringRead :: [Cache.Edit], updated :: Bool
  , requestId :: Text, tracking :: Maybe Tracking
  , messages :: [Text], notice :: Text, preview :: Maybe Cache.Review, changed :: Bool
  , choice,generation :: Text
  , screen :: Maybe Screen, inspection :: Maybe Text, decision :: Maybe Decision
  , receipt :: Text, outcome :: Maybe Screen, destination :: Maybe Text
  , dirty :: Bool, filterText :: Text, comparisons :: Map.Map Text Comparison
  , alert :: Text, selection :: Maybe [Text], paused :: Bool
  , updateReady :: Bool, updateMessage :: Text
  } deriving Eq

initial :: Config -> Location -> Model
initial config location = Model
  { config,location,account=Nothing,epoch=0,retries=0,socket=Nothing,accepted=False
  , current=False,refreshing=False,forceSnapshot=False,status="Connecting…",lastContact="",savedAt=""
  , login=False,retry=False,storageReady=False,storageError=False,entry=Cache.empty,duringRead=[],updated=False
  , requestId="",tracking=Nothing,messages=[],notice="",preview=Nothing,changed=False
  , choice="",generation="",screen=Nothing,inspection=Nothing,decision=Nothing,receipt="",outcome=Nothing,destination=Nothing
  , dirty=False,filterText="",comparisons=Map.empty,alert="",selection=Nothing,paused=False
  , updateReady=False,updateMessage="" }

compatible :: Model -> Bool
compatible m = maybe False (\a -> m.config.protocol `elem` a.session.protocols) m.account

online :: Model -> Bool
online m = m.current && not m.refreshing && m.accepted

data Action
  = Start | Connect | Identified Int (Maybe Session) | SignedOut Int SignIn (Maybe Text) | Cached Int (Maybe Entry) (Maybe Text) (Maybe Text)
  | Ready Int Account | StorageFailed Int | Open Int WS.WebSocket | Incoming Int MisoString | Lost Int Text
  | Retry Int | Expire Text Text | Offline | AccountChanged Text Text | CheckSession | Checked Int (Maybe Session)
  | Login | Logout Text | Move Text | Navigate Location Bool | Back Location | Focus Text Text
  | Decide A.Route A.Query A.Fields | Dismiss | SendDecision Decision P.Action
  | Query Text Bool Location | Dirty | Filter Text | Compare Text Comparison | Selection [Text] | Pause | Refresh Text
  | Available | Later | Restart | Review JSVal | Blocked Text
  | EnterRequest MisoString | Follow | Submit Text V.Task | RetrySubmission
  | ChooseTarget MisoString | ChooseGeneration MisoString | Following Text Text | Send Int Text V.Command | Begin Text Text V.Task | Contact Int Text (Maybe Text)
  | StopFollowing
  | ResumeReview Cache.Review | CancelReview Cache.Review | ShowPreview

type App = Effect () () Model Action

type Sink = Action -> IO ()

activeReview :: Model -> Maybe Text
activeReview m
  | not (compatible m) = Nothing
  | Just pending <- m.decision = Just pending.label
  | isJust m.preview || preparing m = Just "Deployment preview"
  | Just page <- m.screen, Just route <- m.location.route = case route of
      A.Servers | m.location.anchor == "authorise" -> Just "Deployment key publication"
                | "server-" `T.isPrefixOf` m.location.anchor -> Just "Server identity"
                | otherwise -> Nothing
      A.ProjectsHome -> Nothing
      A.DeploymentList | dashboard m.location -> Nothing
      _ | m.dirty || route `elem` [A.Register,A.Add,A.Permissions,A.Migration,A.Setup,A.Workstations,A.DeploymentAction,A.DeploymentList] -> Just page.title
      _ -> Nothing
  | otherwise = Nothing

preparing :: Model -> Bool
preparing m = case m.tracking >>= (.proposed) of
  Just (V.Submit _ V.PrepareReview{}) -> True
  _ -> False

dashboard :: Location -> Bool
dashboard loc = loc.route `elem` [Just A.ProjectsHome,Just A.DeploymentList] &&
  all (\(k,_) -> k `elem` ["access","checked","status","saved","receipt","queued"]) loc.params
