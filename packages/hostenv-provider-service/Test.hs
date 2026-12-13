{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

import Control.Monad (unless)
import "cryptonite" Crypto.Hash (SHA256)
import "cryptonite" Crypto.MAC.HMAC (HMAC (..), hmac)
import qualified "memory" Data.ByteArray as BA
import qualified "memory" Data.ByteArray.Encoding as BAE
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import qualified Data.Text as T
import System.Directory (getTemporaryDirectory, removeFile)
import System.Exit (ExitCode (ExitFailure), exitFailure)
import System.IO (hClose, openTempFile)

import Hostenv.Provider.Service

assert :: Bool -> String -> IO ()
assert cond msg = unless cond $ do
  putStrLn ("FAIL: " <> msg)
  exitFailure

main :: IO ()
main = do
  testGitHubSig
  testGitLabToken
  testCommandSequence
  testNodeDeployFailureIsReported
  testFleetDeployment
  testProjectWithoutDeploymentTargets
  testProjectIdentityForPin
  testServiceHostInPlan
  testTemplateRender
  testGitCredentials
  testReadGitlabSecrets
  putStrLn "ok"


testGitHubSig :: IO ()
testGitHubSig = do
  let secret = "secret"
  let body = BL.fromStrict "payload"
  let digest = hmac secret (BL.toStrict body) :: HMAC SHA256
  let expected = BAE.convertToBase BAE.Base16 (BA.convert digest :: BS.ByteString)
  let header = "sha256=" <> expected
  assert (verifyGitHubSignature secret body header) "github signature should validate"
  assert (not (verifyGitHubSignature secret body "sha256=deadbeef")) "github signature should reject invalid"


testGitLabToken :: IO ()
testGitLabToken = do
  assert (verifyGitLabToken "token" "token") "gitlab token should validate"
  assert (not (verifyGitLabToken "token" "bad")) "gitlab token should reject invalid"


testCommandSequence :: IO ()
testCommandSequence = do
  commands <- newIORef []
  let runner = recordRunner commands (Right (CommandOutput "Prepared project updates.\n[\"node-a\",\"node-b\"]\n" ""))
  result <- runWebhookWith runner (const (pure ())) webhookConfig "acme__site"
  case result of
    Right res -> assert res.webhookOk "webhook run should succeed"
    Left err -> assert False ("webhook run failed: " <> show err)
  cmds <- readIORef commands
  assert (cmds == [webhookPlanCommand, deployCommand "node-a", deployCommand "node-b"])
    "the worker should deploy only the nodes returned by the planner"

testNodeDeployFailureIsReported :: IO ()
testNodeDeployFailureIsReported = do
  let runner spec
        | spec == webhookPlanCommand = pure (Right (CommandOutput "[\"new-node\"]" ""))
        | otherwise = pure (Left (CommandError spec (ExitFailure 1) "" "node-scoped deploy refused"))
  result <- runWebhookWith runner (const (pure ())) webhookConfig "acme__site"
  case result of
    Left err -> assert False ("webhook run failed unexpectedly: " <> show err)
    Right res -> do
      assert (not res.webhookOk) "failed node-scoped deploy should make the webhook fail"
      assert (res.webhookNodes == ["new-node"]) "the failed deployment should identify its node"

testProjectWithoutDeploymentTargets :: IO ()
testProjectWithoutDeploymentTargets = do
  commands <- newIORef []
  let message = "The project has no enabled environments."
  let runner = recordRunner commands (Left (CommandError webhookPlanCommand (ExitFailure 2) "" message))
  result <- runWebhookWith runner (const (pure ())) webhookConfig "acme__site"
  case result of
    Left (WebhookProjectUnavailable reason) -> assert (reason == message) "keep the planner's missing-target guidance"
    _ -> assert False ("expected to report that the project has no deployment targets, got " <> show result)
  cmds <- readIORef commands
  assert (cmds == [webhookPlanCommand]) "the worker must stop when the planner reports no deployment targets"

testFleetDeployment :: IO ()
testFleetDeployment = do
  commands <- newIORef []
  let runner = recordRunner commands (Right (CommandOutput "Prepared project updates.\n[]\n" ""))
  result <- runWebhookWith runner (const (pure ())) webhookConfig "acme__site"
  assert (either (const False) (.webhookOk) result) "the planned fleet deployment should succeed"
  actual <- readIORef commands
  let fleet = CommandSpec "nix" ["run", ".#hostenv-provider", "--", "deploy"] webhookConfig.whWorkDir
  assert (actual == [webhookPlanCommand, fleet]) "a project move or removal should invoke the unfiltered deployment"

testProjectIdentityForPin :: IO ()
testProjectIdentityForPin = do
  let plan = "{\"environments\":{\"first\":{\"providerInput\":\"imported__alias\",\"hostenv\":{\"organisation\":\"acme\",\"project\":\"site\"}},\"second\":{\"providerInput\":\"imported__alias\",\"hostenv\":{\"organisation\":\"acme\",\"project\":\"site\"}}}}"
  assert (projectIdentityForPin "imported__alias" plan == Right ("acme", "site"))
    "a migrated pin should use the deployment plan's project identity"
  assert (either (const True) (const False) (projectIdentityForPin "acme__site" plan))
    "registration should require an environment owned by the actual pin"

testServiceHostInPlan :: IO ()
testServiceHostInPlan = do
  let plan = "{\"environments\":{\"provider\":{\"canonicalHost\":\"provider.example.test\"},\"incomplete\":{}}}"
  assert (serviceHostInPlan "provider" plan == Right (Just "provider.example.test"))
    "use the canonical hostname saved in the plan"
  assert (serviceHostInPlan "external" plan == Right Nothing)
    "allow a service outside the fleet managed by the plan"
  assert (either (const True) (const False) (serviceHostInPlan "incomplete" plan))
    "reject a provider environment without a canonical hostname"

webhookConfig :: WebhookConfig
webhookConfig = WebhookConfig "/provider" "/provider/generated/plan.json"

webhookPlanCommand :: CommandSpec
webhookPlanCommand =
  CommandSpec "nix" ["run", ".#hostenv-provider", "--", "plan", "--update-projects", "acme__site", "--webhook-project", "acme__site"] webhookConfig.whWorkDir

deployCommand :: T.Text -> CommandSpec
deployCommand node = CommandSpec "nix" ["run", ".#hostenv-provider", "--", "deploy", "--node", node] webhookConfig.whWorkDir

recordRunner :: IORef [CommandSpec] -> Either CommandError CommandOutput -> CommandRunner
recordRunner ref planResult spec = do
  modifyIORef' ref (<> [spec])
  pure (if spec == webhookPlanCommand then planResult else Right (CommandOutput "" ""))

testTemplateRender :: IO ()
testTemplateRender = do
  let output = renderProjectPin "acme__site" "git+https://gitlab.com/acme/site.git"
  assert (T.isInfixOf "[inputs.\"acme__site\"]\ngroup = \"projects\"" output) "Tack should register the pin in the project group"
  assert (T.isInfixOf "dir = \".hostenv\"" output) "Tack should fetch the project's .hostenv flake"


testGitCredentials :: IO ()
testGitCredentials = do
  let rendered = renderGitCredentials [("https://gitlab.com/acme/site.git", "token123")]
  assert (T.isInfixOf "oauth2:token123@gitlab.com" rendered) "credentials should inject token"
  let config = renderGitAuthConfig [("https://gitlab.com/acme/site.git", "token123")]
  assert (T.isInfixOf "[http \"https://gitlab.com/acme/site.git\"]" config) "the Git header should be limited to the project's URL"
  assert (T.isInfixOf "extraHeader = Authorization: Basic b2F1dGgyOnRva2VuMTIz" config) "the Git header should use OAuth credentials"


testReadGitlabSecrets :: IO ()
testReadGitlabSecrets = do
  tmpDir <- getTemporaryDirectory
  (path, handle) <- openTempFile tmpDir "gitlab-secrets"
  hClose handle
  writeFile path "client_id=abc123\n# comment\nclient_secret=def456\n"
  result <- readGitlabSecrets path
  secrets <- either (fail . T.unpack) pure result
  writeFile path "client_secret=private-value"
  invalid <- readGitlabSecrets path
  assert (case invalid of
    Left msg -> "client_id" `T.isInfixOf` msg && not ("private-value" `T.isInfixOf` msg)
    Right _ -> False) "Incomplete OAuth credentials should identify the required fields without printing their values"
  BS.writeFile path (BS.pack [255])
  badEncoding <- readGitlabSecrets path
  assert (either (T.isInfixOf "UTF-8") (const False) badEncoding) "An unreadable encoding should explain how to save the OAuth file"
  removeFile path
  missing <- readGitlabSecrets path
  assert (either (T.isInfixOf (T.pack path)) (const False) missing) "Missing OAuth credentials should identify the file to create"
  assert (secrets.gitlabClientId == "abc123") "readGitlabSecrets should parse client_id"
  assert (secrets.gitlabClientSecret == "def456") "readGitlabSecrets should parse client_secret"
