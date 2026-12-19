{-# LANGUAGE NoFieldSelectors #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.UI.Router
  ( uiApp
  ) where

import Data.Text (Text)
import qualified Data.Text as T
import Network.HTTP.Types (methodGet, methodPost, status404)
import qualified Network.Wai as Wai
import Network.Wai (Application, responseLBS)

import Hostenv.Provider.Config (AppConfig(..), normalizeBasePath)
import Hostenv.Provider.Migration (ReviewedChange)
import Hostenv.Provider.UI.Dashboard (Destination(..))
import Hostenv.Provider.UI.Helpers (respondRedirect)
import Hostenv.Provider.UI.Handlers
  ( handleAddProjectGet
  , handleAddProjectPost
  , handleRepositoryAccess
  , handleIndex
  , handleDeploymentAction
  , handleHostKeys
  , AccessSetup
  , handleRegisterProject
  , handleLogin
  , handleLogout
  , handleMigration
  , handleOauthCallback
  , handleOauthStart
  )


uiApp :: AppConfig -> Bool -> Maybe (ReviewedChange, IO ()) -> AccessSetup -> Maybe Application -> Application
uiApp cfg active migration deploymentKey setup req respond = do
  let AppConfig { appUiBasePath = basePath } = cfg
  case stripBasePath basePath (Wai.pathInfo req) of
    Nothing -> respond (responseLBS status404 [] "")
    Just ["setup"] | Just form <- setup -> form req respond
    Just [] | Just _ <- setup -> respondRedirect respond cfg "/setup"
    Just rest -> routeUi cfg active migration deploymentKey rest req respond

stripBasePath :: Text -> [Text] -> Maybe [Text]
stripBasePath base segments =
  let baseSegs = filter (/= "") (T.splitOn "/" (normalizeBasePath base))
   in if baseSegs == []
        then Just segments
        else case splitAt (length baseSegs) segments of
          (prefix, remainder) | prefix == baseSegs -> Just remainder
          _ -> Nothing

routeUi :: AppConfig -> Bool -> Maybe (ReviewedChange, IO ()) -> AccessSetup -> [Text] -> Application
routeUi cfg active migration deploymentKey segments req respond =
  case segments of
    [] ->
      case Wai.requestMethod req of
        m | m == methodGet ->
          if active then handleIndex cfg deploymentKey Projects req respond else respondRedirect respond cfg "/migration"
        _ -> respond (responseLBS status404 [] "")
    ["repository-access"] | Wai.requestMethod req `elem` [methodGet, methodPost] ->
      handleRepositoryAccess cfg (if active then Nothing else migration) req respond
    ["login"] ->
      case Wai.requestMethod req of
        m | m == methodGet -> handleLogin cfg req respond
        _ -> respond (responseLBS status404 [] "")
    ["logout"] ->
      case Wai.requestMethod req of
        m | m == methodGet -> handleLogout cfg req respond
        _ -> respond (responseLBS status404 [] "")
    ["oauth", "gitlab", "start"] ->
      case Wai.requestMethod req of
        m | m == methodGet -> handleOauthStart cfg req respond
        _ -> respond (responseLBS status404 [] "")
    ["oauth", "gitlab", "callback"] ->
      case Wai.requestMethod req of
        m | m == methodGet -> handleOauthCallback cfg req respond
        _ -> respond (responseLBS status404 [] "")
    ["migration"] | Just (job, activate) <- migration ->
      handleMigration cfg job activate req respond
    ["host-keys"] | active, Wai.requestMethod req `elem` [methodGet, methodPost] ->
      handleHostKeys cfg deploymentKey req respond
    ["deployments"] | active, Wai.requestMethod req == methodGet ->
      handleIndex cfg deploymentKey Deployments req respond
    ["deployment"] | active, Wai.requestMethod req == methodPost ->
      handleDeploymentAction cfg deploymentKey req respond
    ["register-project"] | active, Wai.requestMethod req `elem` [methodGet, methodPost] ->
      handleRegisterProject cfg req respond
    ["add-project"] | active ->
      case Wai.requestMethod req of
        m | m == methodPost -> handleAddProjectPost cfg req respond
        m | m == methodGet -> handleAddProjectGet cfg req respond
        _ -> respond (responseLBS status404 [] "")
    _ -> respond (responseLBS status404 [] "")
