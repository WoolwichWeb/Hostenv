{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PackageImports #-}

import Control.Monad (unless)
import "cryptonite" Crypto.Hash (SHA256)
import "cryptonite" Crypto.MAC.HMAC (HMAC (..), hmac)
import qualified Data.ByteArray as BA
import qualified Data.ByteArray.Encoding as BAE
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Lazy.Char8 as BLC
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import qualified Data.Text as T
import System.Directory (getTemporaryDirectory, removeFile)
import System.Exit (ExitCode (ExitFailure), exitFailure)
import System.IO (hClose, openTempFile)
import System.IO.Temp (withSystemTempDirectory)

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
  testRemovedEnvironmentRequiresUnfilteredDeploy
  testProjectWithoutDeploymentTargets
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
testCommandSequence = withSystemTempDirectory "provider-webhook" $ \workDir -> do
  let planJson =
        BLC.pack
          "{\"environments\":{\"env-a\":{\"hostenv\":{\"organisation\":\"acme\",\"project\":\"site\",\"projectNameHash\":\"hash-main\"},\"node\":\"node-a\"},\"env-b\":{\"hostenv\":{\"organisation\":\"acme\",\"project\":\"site\",\"projectNameHash\":\"hash-dev\"},\"node\":\"node-b\"}}}"
  ref <- newIORef ([] :: [CommandSpec])
  let runner = recordRunner ref
  let cfg = WebhookConfig workDir "/published-plan.json"
  let proj = ProjectRef "acme" "site" "acme__site"
  result <- runWebhookWith runner (const (pure ())) (const (pure planJson)) cfg proj
  case result of
    Left err -> assert False ("webhook run failed: " <> show err)
    Right res -> do
      assert (res.webhookOk) "webhook run should succeed"
      cmds <- readIORef ref
      let expected =
            prepareCommands workDir <>
            [ CommandSpec "git" ["add", "--", "flake.lock"] workDir
            , CommandSpec "nix" ["run", ".#hostenv-provider", "--", "plan"] workDir
            , CommandSpec "nix" ["run", ".#hostenv-provider", "--", "deploy", "--node", "node-a"] workDir
            , CommandSpec "nix" ["run", ".#hostenv-provider", "--", "deploy", "--node", "node-b"] workDir
            ]
      assert (cmds == expected) "webhook command sequence should match"


testNodeDeployFailureIsReported :: IO ()
testNodeDeployFailureIsReported = withSystemTempDirectory "provider-webhook" $ \workDir -> do
  let planJson =
        BLC.pack
          "{\"environments\":{\"env-a\":{\"hostenv\":{\"organisation\":\"acme\",\"project\":\"site\",\"projectNameHash\":\"hash-main\"},\"node\":\"new-node\"}}}"
  ref <- newIORef ([] :: [CommandSpec])
  let runner spec = do
        if spec.cmdArgs == ["run", ".#hostenv-provider", "--", "deploy", "--node", "new-node"]
          then do
            modifyIORef' ref (<> [spec])
            pure (Left (CommandError spec (ExitFailure 1) "" "node-scoped deploy refused"))
          else recordRunner ref spec
  let cfg = WebhookConfig workDir "/published-plan.json"
  let proj = ProjectRef "acme" "site" "acme__site"
  result <- runWebhookWith runner (const (pure ())) (const (pure planJson)) cfg proj
  case result of
    Left err -> assert False ("webhook run failed unexpectedly: " <> show err)
    Right res -> do
      assert (not res.webhookOk) "failed node-scoped deploy should make the webhook fail"
      assert (res.webhookNodes == ["new-node"]) "webhook should deploy only the project's current destination node"
      cmds <- readIORef ref
      let expected =
            prepareCommands workDir <>
            [ CommandSpec "git" ["add", "--", "flake.lock"] workDir
            , CommandSpec "nix" ["run", ".#hostenv-provider", "--", "plan"] workDir
            , CommandSpec "nix" ["run", ".#hostenv-provider", "--", "deploy", "--node", "new-node"] workDir
            ]
      assert (cmds == expected) "webhook should delegate node lifecycle safety to hostenv-provider deploy"


testRemovedEnvironmentRequiresUnfilteredDeploy :: IO ()
testRemovedEnvironmentRequiresUnfilteredDeploy = withSystemTempDirectory "provider-webhook" $ \workDir -> do
  let previousPlan =
        BLC.pack
          "{\"environments\":{\"prod\":{\"hostenv\":{\"organisation\":\"acme\",\"project\":\"site\",\"projectNameHash\":\"hash-prod\"},\"node\":\"node-b\"}}}"
  let currentPlan =
        BLC.pack
          "{\"environments\":{}}"
  let loadPlan path = pure (if path == "/published-plan.json" then previousPlan else currentPlan)
  commandsRef <- newIORef ([] :: [CommandSpec])
  let runner = recordRunner commandsRef
  let cfg = WebhookConfig workDir "/published-plan.json"
  let proj = ProjectRef "acme" "site" "acme__site"
  result <- runWebhookWith runner (const (pure ())) loadPlan cfg proj
  case result of
    Left (WebhookFleetDeployRequired err) -> do
      assert ("prod" `T.isInfixOf` err) "removal error should name the removed environment"
      assert ("nix run .#hostenv-provider -- deploy" `T.isInfixOf` err) "removal error should require an unfiltered provider deploy"
      cmds <- readIORef commandsRef
      assert (cmds == prepareCommands workDir) "environment removal should stop before publishing the lock or plan"
    Left err -> assert False ("unexpected webhook error: " <> show err)
    Right _ -> assert False "environment removal should fail closed instead of guessing a cleanup node"

testProjectWithoutDeploymentTargets :: IO ()
testProjectWithoutDeploymentTargets = withSystemTempDirectory "provider-webhook" $ \workDir -> do
  commands <- newIORef []
  let cfg = WebhookConfig workDir "/published-plan.json"
  let proj = ProjectRef "acme" "site" "acme__site"
  result <- runWebhookWith (recordRunner commands) (const (pure ())) (const (pure "{\"environments\":{}}")) cfg proj
  case result of
    Left (WebhookProjectUnavailable _) -> do
      cmds <- readIORef commands
      assert (cmds == prepareCommands workDir) "a project without deployment targets should stop before publication"
    _ -> assert False ("expected to report that the project has no deployment targets, got " <> show result)


prepareCommands :: FilePath -> [CommandSpec]
prepareCommands workDir =
  [ CommandSpec "nix" ["flake", "update", "--output-lock-file", "candidate", "--", "acme__site"] workDir
  , CommandSpec "nix" (nixFlags <> ["eval", "--impure", "--raw", "--expr", "builtins.currentSystem"]) workDir
  , CommandSpec "nix" (nixFlags <> ["build", "--no-link", "--print-out-paths", "--no-update-lock-file", "--no-write-lock-file", "--reference-lock-file", "candidate", ".#lib.provider.planPaths.x86_64-linux.plan"]) workDir
  ]

nixFlags :: [T.Text]
nixFlags = ["--extra-experimental-features", "nix-command flakes"]

recordRunner :: IORef [CommandSpec] -> CommandRunner
recordRunner ref spec = do
  case spec.cmdArgs of
    ["flake", "update", "--output-lock-file", candidate, "--", _] ->
      BLC.writeFile (T.unpack candidate) "{\"root\":\"root\",\"nodes\":{\"root\":{\"inputs\":{\"acme__site\":\"acme\"}}}}"
    _ -> pure ()
  let (args, output) = case spec.cmdArgs of
        ["flake", "update", "--output-lock-file", _, "--", input] ->
          (["flake", "update", "--output-lock-file", "candidate", "--", input], "")
        opts | "eval" `elem` opts -> (opts, "x86_64-linux")
        opts | (before, "--reference-lock-file":_:after) <- break (== "--reference-lock-file") opts ->
          (before <> ["--reference-lock-file", "candidate"] <> after, "/candidate-plan.json")
        opts -> (opts, "")
  modifyIORef' ref (<> [spec { cmdArgs = args }])
  pure (Right (CommandOutput output ""))

testTemplateRender :: IO ()
testTemplateRender = do
  let template = "inputs = {\\n{{HOSTENV_PROJECT_INPUTS}}\\n};"
  let inputs = renderProjectInputs [("acme__site", "gitlab:acme/site?dir=.hostenv")]
  case renderFlakeTemplate template inputs of
    Left err -> assert False ("renderFlakeTemplate failed: " <> show err)
    Right out -> assert (T.isInfixOf "acme__site.url" out) "template should include rendered inputs"


testGitCredentials :: IO ()
testGitCredentials = do
  let rendered = renderGitCredentials [("https://gitlab.com/acme/site.git", "token123")]
  assert (T.isInfixOf "oauth2:token123@gitlab.com" rendered) "credentials should inject token"


testReadGitlabSecrets :: IO ()
testReadGitlabSecrets = do
  tmpDir <- getTemporaryDirectory
  (path, handle) <- openTempFile tmpDir "gitlab-secrets"
  hClose handle
  writeFile path "client_id=abc123\n# comment\nclient_secret=def456\n"
  secrets <- readGitlabSecrets path
  removeFile path
  assert (secrets.gitlabClientId == "abc123") "readGitlabSecrets should parse client_id"
  assert (secrets.gitlabClientSecret == "def456") "readGitlabSecrets should parse client_secret"
