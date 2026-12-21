{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE NoFieldSelectors #-}

module TestDeployVerification (main) where

import Control.Concurrent.Async (link, withAsync)
import Control.Exception (bracket)
import Control.Monad (forever, unless)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KM
import Data.Bits (testBit)
import Data.ByteString.Char8 qualified as BSC
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Word (Word32)
import Hostenv.Provider.DeployVerification
import Network.Socket qualified as Socket
import System.Environment (getArgs, setEnv, unsetEnv)
import System.Exit (exitFailure)
import System.Exit qualified as Exit
import System.IO (BufferMode (NoBuffering), IOMode (ReadWriteMode), hClose, hSetBuffering)
import System.IO.Error (catchIOError, isResourceVanishedError)
import System.Process (readProcessWithExitCode)

assert :: Bool -> Text -> IO ()
assert cond msg =
    unless cond $ do
        putStrLn ("FAIL: " <> show msg)
        exitFailure

httpMethod :: Text -> HttpMethod
httpMethod value =
    case A.fromJSON (A.String value) of
        A.Success method -> method
        A.Error reason -> error reason

mkRequest :: VerificationRequest
mkRequest =
    VerificationRequest
        { vrVirtualHost = "www.example.test"
        , vrScheme = CheckHttp
        , vrPath = "/"
        , vrMethod = httpMethod "GET"
        , vrTargetHostSource = TargetNodeConnectionHost
        , vrFollowRedirects = False
        , vrTimeoutSeconds = 10
        , vrTlsMode = TlsStrict
        }

mkSpec :: [VerificationConstraint] -> EnvVerificationSpec
mkSpec = mkSpecWithRequest mkRequest

mkSpecWithRequest :: VerificationRequest -> [VerificationConstraint] -> EnvVerificationSpec
mkSpecWithRequest request constraints =
    EnvVerificationSpec
        { evEnable = True
        , evEnforce = True
        , evChecks =
            [ case mkVerificationCheck "drupal-homepage" "httpHostHeaderCurl" request constraints of
                Left reason -> Left ("drupal-homepage", reason)
                Right check -> Right check
            ]
        }

mkCurlOutput :: Text -> Int -> BSC.ByteString
mkCurlOutput body status =
    TE.encodeUtf8 (body <> "\n__HOSTENV_PROVIDER_HTTP_STATUS__:" <> T.justifyRight 3 '0' (T.pack (show status)) <> "\n")

main :: IO ()
main = getArgs >>= \args -> case args of
    [] -> testUnit
    ["loopback"] -> testLoopback
    _ -> fail "Expected no arguments or loopback."

testUnit :: IO ()
testUnit = do
    assert
        (case parseEnvVerificationSpec KM.empty of
            Right spec -> spec.evEnable && spec.evEnforce && null spec.evChecks
            Left _ -> False)
        "missing deploymentVerification should use defaults"

    let request = A.object ["virtualHost" .= ("www.example.test" :: Text)]
    let invalidRegex = A.object ["rule" .= ("stdoutRegexMustMatch" :: Text), "value" .= ("[" :: Text)]
    let checks =
            [ A.object ["request" .= request]
            , A.object ["request" .= request, "constraints" .= [invalidRegex]]
            ]
    let verification = KM.singleton "deploymentVerification" (A.object ["checks" .= checks])
    assert
        (case parseEnvVerificationSpec verification of
            Right spec -> case verificationSettingsErrors spec of
                [reason] ->
                    "verification-check" `T.isPrefixOf` reason
                        && "$.deploymentVerification.checks[1]" `T.isInfixOf` reason
                        && "stdoutRegexMustMatch" `T.isInfixOf` reason
                _ -> False
            Left _ -> False)
        "a malformed regex in the second unnamed check should report its name, index and rule"

    let legacyConnPlan =
            asObject $
                A.object
                    [ "hostenvHostname" .= ("hosting.test" :: Text)
                    , "nodeConnections"
                        .= A.object
                            [ "node-a"
                                .= A.object
                                    [ "hostname" .= ("bastion.example.test" :: Text)
                                    , "sshOpts" .= ["-J" :: Text, "jump.example.test"]
                                    ]
                            ]
                    ]
    connections <- either (fail . T.unpack) pure (readConnections "test plan" legacyConnPlan)
    let legacyConn = nodeConnectionFor connections "node-a"
    assert (connectionUser connections == "deploy" && nodeConnectionFor connections "node-b" == NodeConnection "node-b.hosting.test" [])
        "use the default user and address only when the settings are absent"
    let invalid field value = case readConnections "test plan" (KM.insert field value legacyConnPlan) of
            Left err -> T.isInfixOf "test plan" err
            Right _ -> False
    assert (all (invalid "deployUser") [A.Null, A.String " ", A.Bool False]
        && all (invalid "nodeConnections") [A.Null, A.String "invalid", A.object ["node-b" .= A.Null]]
        && invalid "hostenvHostname" (A.String ""))
        "malformed SSH settings must stop the operation before it selects a default target"
    let broken field value = case readConnections "test plan" (KM.insert "nodeConnections"
            (A.object ["node-b" .= A.object [field .= value]]) legacyConnPlan) of
            Left err -> T.isInfixOf "node-b" err && T.isInfixOf "nodeConnections" err
            Right _ -> False
    assert (all (broken "sshOpts") [A.Null, A.String "-p 2222", A.toJSON [1 :: Int]]
        && all (broken "hostname") [A.Null, A.String " ", A.Bool False])
        "report the server with invalid SSH options or hostname even before it is selected"


    assert
        (legacyConn.hostname == "bastion.example.test")
        "node connections should keep SSH hostname overrides"

    assert
        (canonicalNodeHostname "hosting.test" "node-a" == "node-a.hosting.test")
        "deployment verification should derive the canonical public node hostname"

    assert
        (legacyConn.sshOpts == ["-J", "jump.example.test"])
        "node connections should preserve SSH options"

    let oldConnPlan =
            asObject $
                A.object
                    [ "hostenvHostname" .= ("hosting.test" :: Text)
                    , "nodeConnections"
                        .= A.object
                            [ "node-a"
                                .= A.object
                                    [ "hostname" .= ("bastion.example.test" :: Text)
                                    , "verificationHostname" .= ("frontend.node-a.hosting.test" :: Text)
                                    , "sshOpts" .= ["-J" :: Text, "jump.example.test"]
                                    ]
                            ]
                    ]

    oldConnections <- either (fail . T.unpack) pure (readConnections "test plan" oldConnPlan)
    let oldConn = nodeConnectionFor oldConnections "node-a"

    assert
        (oldConn.hostname == "bastion.example.test")
        "old verificationHostname fields should be ignored without changing the SSH hostname"

    assert
        (oldConn.sshOpts == ["-J", "jump.example.test"])
        "old verificationHostname fields should be ignored without changing SSH options"

    let verifyBody body constraints = firstResult <$> runEnvVerificationWith
            (\_ -> pure (Exit.ExitSuccess, mkCurlOutput body 200, ""))
            "backend04.hostenv.sh"
            (mkSpec constraints)
    let drupalGenerator = StdoutRegexMustMatch "<meta[[:space:]]+name=\"Generator\"[[:space:]]+content=\"Drupal [0-9]"
    drupal <- verifyBody "<html>\n<meta\tname=\"Generator\" content=\"Drupal 11\" />\n</html>" [drupalGenerator]
    assert drupal.vcrPassed "the built-in Drupal pattern should match its generator tag"
    splitTag <- verifyBody "<meta\n name=\"Generator\" content=\"Drupal 11\" />" [drupalGenerator]
    assert (not splitTag.vcrPassed) "a match must not span multiple response lines"
    anchored <- verifyBody "before\nready\nafter\n" [StdoutRegexMustMatch "^ready$"]
    assert anchored.vcrPassed "anchors should match an individual response line"
    literalBackslash <- verifyBody "literal \\1" [StdoutRegexMustMatch "^literal \\\\1$"]
    assert literalBackslash.vcrPassed "an escaped backslash before a digit should match literally"
    characterClass <- verifyBody "1" [StdoutRegexMustMatch "^[[:digit:]\\1]$"]
    assert characterClass.vcrPassed "a backslash inside a bracket expression is literal"
    alternatives <- verifyBody "ready\n" [StdoutRegexMustMatch "^healthy$\n^ready$"]
    assert alternatives.vcrPassed "newlines in a pattern should separate alternatives"
    emptyPattern <- verifyBody "ready\n" [StdoutRegexMustMatch ""]
    assert emptyPattern.vcrPassed "an empty pattern should match any response line"
    empty <- verifyBody "" [StdoutRegexMustMatch "^$"]
    assert (not empty.vcrPassed) "an empty response has no lines to match"

    capturedArgs <- newIORef ([] :: [Text])
    _ <-
        runEnvVerificationWith
            ( \args -> do
                writeIORef capturedArgs args
                pure (Exit.ExitSuccess, mkCurlOutput "<meta name=\"Generator\" content=\"Drupal 11\" />" 200, "")
            )
            "backend04.hostenv.sh"
            ( mkSpecWithRequest
                (mkRequest{vrScheme = CheckHttps, vrPath = "/user/login"})
                [AllowNonZeroExitStatus False, MinHttpStatus 200, MaxHttpStatus 299, StdoutRegexMustMatch "Generator"]
            )
    httpsArgs <- readIORef capturedArgs
    assert
        ("::backend04.hostenv.sh:443" `elem` httpsArgs && last httpsArgs == "https://www.example.test/user/login")
        "the HTTPS check should use the deployment node while keeping the site hostname and path"
    assert
        ("--disable" `isFirstArgument` httpsArgs && "--location" `notElem` httpsArgs && "--insecure" `notElem` httpsArgs)
        "curl should ignore local settings, keep redirects disabled and verify strict HTTPS"

    legacy <- runEnvVerificationWith
        (\_ -> fail "A legacy redirect check must not make a request.")
        "new-node.hosting.test"
        (mkSpecWithRequest mkRequest{vrFollowRedirects = True} [])
    assert (not (firstResult legacy).vcrPassed) "a legacy redirect check requires replanning"

    let pathErrors path = verificationSettingsErrors (mkSpecWithRequest mkRequest{vrPath = path} [])
    assert (not (null (pathErrors "/health check")) && null (pathErrors "/health%20check"))
        "health check paths must encode spaces before deployment"
    let virtualHostErrors host = verificationSettingsErrors (mkSpecWithRequest mkRequest{vrVirtualHost = host} [])
    let maxLabel = T.replicate 63 "a"
    let maxHostname = T.intercalate "." [maxLabel, maxLabel, maxLabel, T.replicate 61 "a"]
    assert (all (null . virtualHostErrors) ["www.example.test", "my-site.example.test.", "192.0.2.1", "localhost", maxHostname])
        "health check hostnames should accept DNS names, IPv4 addresses and a trailing root dot"
    assert (all (not . null . virtualHostErrors)
        ["", ".", ".example.test", "www..example.test", "example.test..", "example.test:80", "-site.example.test"
        , "site-.example.test", "under_score.example.test", T.snoc maxLabel 'a', T.snoc maxHostname 'a'])
        "health check hostnames should reject malformed or overlong DNS labels"
    let parsesMethod value = case A.fromJSON (A.String value) :: A.Result HttpMethod of
            A.Success _ -> True
            A.Error _ -> False
    assert (all (not . parsesMethod) ["", "GET HEAD", "GET\r\n", "MÉTHOD"])
        "HTTP methods must be non-empty tokens"
    assert (all parsesMethod ["GET", "HEAD", "X-CHECK"])
        "standard and custom HTTP method tokens should parse"
    let regexErrors rule = verificationSettingsErrors (mkSpec [rule])
    let shorthandRule = StdoutRegexMustMatch "^errors{,2}$"
    let regexWarnings rule = verificationSettingsWarnings (mkSpec [rule])
    assert (null (regexErrors shorthandRule) && any (T.isInfixOf "{0,2}") (regexWarnings shorthandRule))
        "the GNU shorthand should warn without rejecting the settings"
    let unboundedRule = StdoutRegexMustMatch "^oks{,}$"
    assert (null (regexErrors unboundedRule) && any (T.isInfixOf "Use *") (regexWarnings unboundedRule))
        "the unbounded GNU shorthand should suggest * without rejecting the settings"
    assert (all (null . regexWarnings . StdoutRegexMustMatch) ["^errors{0,2}$", "^errors\\{,2}$", "^[{,2}]+$", "^oks*$", "^oks\\{,}$", "^[{,}]+$"])
        "ordinary quantifiers and literal braces should not warn"
    shorthandLiteral <- verifyBody "errors{,2}" [shorthandRule]
    assert shorthandLiteral.vcrPassed "the warning should not rewrite the pattern"
    unboundedLiteral <- verifyBody "oks{,}" [unboundedRule]
    assert unboundedLiteral.vcrPassed "the unbounded warning should not rewrite the pattern"
    assert (any (T.isInfixOf "stdoutRegexMustMatch") (regexErrors (StdoutRegexMustMatch "["))
        && any (T.isInfixOf "stderrRegexMustNotMatch") (regexErrors (StderrRegexMustNotMatch "(")))
        "parsing should identify malformed patterns in both regex rules"
    assert (any (T.isInfixOf "Backreferences such as \\1 are unsupported")
        (regexErrors (StderrRegexMustNotMatch "^warning$\n^(ERROR) (\\1)+$")))
        "parsing should reject backreferences inside a nested expression"
    assert (all (any (T.isInfixOf "Unknown character class [:digti:]") . regexErrors . StderrRegexMustNotMatch)
        ["error[[:digti:]]", "error[^[:digti:][:digit:]]"])
        "unknown character classes should fail to parse in both kinds of bracket expression"
    assert (all (any (T.isInfixOf "Malformed character class") . regexErrors . StderrRegexMustNotMatch)
        ["error[[:digit]]", "error[^[:alpha:][:digit]]", "error[[::]]", "error[:digit:]", "error[^:digit:]"])
        "character classes require a name, colons and both pairs of brackets"
    assert (all (any (T.isInfixOf "Malformed collating element or equivalence class") . regexErrors . StderrRegexMustNotMatch)
        ["error[[.a]]", "error[[=a]]"])
        "malformed collation syntax should not be read as literal text"
    literalClassOpener <- verifyBody "[:" [StdoutRegexMustMatch "^[[]:$"]
    assert literalClassOpener.vcrPassed "a literal opening bracket followed by a colon should still match"
    literalColon <- verifyBody ":" [StdoutRegexMustMatch "^[:]$"]
    assert literalColon.vcrPassed "a literal colon inside a bracket expression should still match"
    colonAndDigits <- verifyBody "12:34" [StdoutRegexMustMatch "^[:0-9:]+$"]
    assert colonAndDigits.vcrPassed "colons may surround a range in a bracket expression"
    invertedColonAndDigits <- verifyBody "x" [StdoutRegexMustMatch "^[^:0-9:]$"]
    assert invertedColonAndDigits.vcrPassed "colons may surround a range in a negated bracket expression"
    assert (all (not . null . regexErrors . StderrRegexMustNotMatch)
        ["error\\s5", "error\\w", "error[[.a.]]", "error[[=a=]]"])
        "syntax that TDFA silently treats as literals should fail to parse"
    assert (all (any (T.isInfixOf "too large after expanding repetitions") . regexErrors . StdoutRegexMustMatch)
        ["a{129}", "a{4000,}", "a{2,50000}", "(a{100}){100}", "a{18446744073709551616}", "[A-[:a:]{18446744073709551616}", "[A-\x04ff]{2}\n[a-\x04ff]{2}"])
        "both single counts and nested repetitions should stay within the expansion limit"
    assert (all (any (T.isInfixOf "character ranges") . regexErrors . StdoutRegexMustMatch)
        ["[A-\x10000]", "[^A-\x10000]", "[A-\x04ff]{4}"])
        "wide ranges should count towards the expansion limit, including under repetition"
    repeated <- verifyBody "error500" [StdoutRegexMustMatch "^error[[:digit:]]{3}$"]
    assert repeated.vcrPassed "character classes and modest repetitions should still match"
    unicodeRange <- verifyBody "βγ" [StdoutRegexMustMatch "^[α-ω]{2}$"]
    assert unicodeRange.vcrPassed "a modest Unicode range should still match"
    let samples = iterate (\n -> 1664525 * n + 1013904223) (1 :: Word32)
    let variedBody = T.pack (take 262144 [if testBit n 31 then 'a' else 'b' | n <- samples])
    expensive <- verifyBody variedBody [StdoutRegexMustMatch "(a|b)*a(a|b){17}c"]
    assert (not expensive.vcrPassed && any (T.isInfixOf "used too much memory") expensive.vcrFailures)
        "matching must fail gracefully if the matcher allocates too much"
    normal <- verifyBody (T.replicate (1024 * 1024) "a") [StdoutRegexMustMatch "z"]
    assert (any (T.isInfixOf "did not match") normal.vcrFailures)
        "an ordinary match should finish within the budget even for a full-sized response"
    literalCount <- verifyBody "a{50000}" [StdoutRegexMustMatch "^a\\{50000}$"]
    assert literalCount.vcrPassed "escaped braces should match a literal count"
    classCount <- verifyBody "5" [StdoutRegexMustMatch "^[[:alpha:]{50000}]$"]
    assert classCount.vcrPassed "braces and digits inside brackets should stay literal"
    let withStatusBounds = mkVerificationCheck "health" "httpHostHeaderCurl" mkRequest
    assert (case withStatusBounds [MinHttpStatus 200, MinHttpStatus 299, MaxHttpStatus 200] of
        Left _ -> True
        Right _ -> False) "the strongest minimum must not exceed the maximum"
    assert (case withStatusBounds [MinHttpStatus 200, MaxHttpStatus 200] of
        Right _ -> True
        Left _ -> False) "a range allowing one status should parse"
    assert (case (withStatusBounds [MaxHttpStatus 99], withStatusBounds [MinHttpStatus 600]) of
        (Left _, Left _) -> True
        _ -> False) "a range entirely outside the HTTP status codes must fail to parse"
    assert (case (withStatusBounds [MaxHttpStatus 100], withStatusBounds [MinHttpStatus 599]) of
        (Right _, Right _) -> True
        _ -> False) "a range including either end of the HTTP status codes should parse"

    resultsFail <-
        runEnvVerificationWith
            (\_ -> pure (Exit.ExitSuccess, mkCurlOutput "Moved Permanently" 301, ""))
            "backend04.hostenv.sh"
            (mkSpec [AllowNonZeroExitStatus False, MinHttpStatus 200, MaxHttpStatus 399, StdoutRegexMustMatch "Generator"])
    let failResult = case firstResult resultsFail of
            VerificationCheckResult{vcrPassed = passed} -> passed
    assert (not failResult) "301 response without generator should fail by default"

    resultsRedirectOk <-
        runEnvVerificationWith
            (\_ -> pure (Exit.ExitSuccess, mkCurlOutput "Moved Permanently" 301, ""))
            "backend04.hostenv.sh"
            ( mkSpec
                [ AllowNonZeroExitStatus False
                , MinHttpStatus 200
                , MaxHttpStatus 399
                , SkipStdoutRegexOnRedirect True
                , StdoutRegexMustMatch "Generator"
                ]
            )
    let redirectOkResult = firstResult resultsRedirectOk
    let redirectOkPassed = case redirectOkResult of
            VerificationCheckResult{vcrPassed = passed} -> passed
    assert redirectOkPassed "301 response should pass when skipStdoutRegexOnRedirect=true"

    transport <- firstResult <$> runEnvVerificationWith
        (\_ -> pure (Exit.ExitFailure 60, mkCurlOutput "" 0, "curl: (60) SSL certificate problem: unable to get local issuer certificate\n"))
        "new-node.hosting.test"
        (mkSpecWithRequest mkRequest{vrScheme = CheckHttps}
            [AllowNonZeroExitStatus True, StderrRegexMustNotMatch "certificate problem"])
    let failures = T.unlines transport.vcrFailures
    assert (not transport.vcrPassed && transport.vcrHttpStatus == Nothing)
        "a certificate failure must fail even when the check allows a non-zero exit status"
    assert ("unable to get local issuer certificate" `T.isInfixOf` failures
        && "matched a forbidden regular expression: certificate problem" `T.isInfixOf` failures)
        "the certificate diagnostic and configured stderr constraint should both be reported"

    putStrLn "ok"
  where
    isFirstArgument argument arguments = take 1 arguments == [argument]

testLoopback :: IO ()
testLoopback = Socket.withSocketsDo $
    bracket (Socket.socket Socket.AF_INET Socket.Stream Socket.defaultProtocol) Socket.close $ \listener -> do
        Socket.bind listener (Socket.SockAddrInet 0 (Socket.tupleToHostAddress (127, 0, 0, 1)))
        Socket.listen listener 4
        port <- Socket.socketPort listener
        setEnv "http_proxy" ("http://127.0.0.1:" <> show port)
        mapM_ unsetEnv ["no_proxy", "NO_PROXY"]
        requests <- newIORef []
        withAsync (forever (serve listener requests)) $ \proxy -> do
            link proxy
            let verify path constraints = firstResult <$> runEnvVerification "new-node.hosting.test"
                    (mkSpecWithRequest mkRequest{vrPath = path} constraints)
                statusOnly = [MinHttpStatus 200, MaxHttpStatus 299]
            -- Public traffic reaches a healthy old site.
            (publicCode, publicBody, _) <- readProcessWithExitCode "curl"
                ["--disable", "--silent", "--max-time", "5", "http://old.example.test/ready"] ""
            assert (publicCode == Exit.ExitSuccess && publicBody == "ready") "the old public site should be healthy"

            healthy <- verify "/ready" (StdoutRegexMustMatch "^ready$" : statusOnly)
            assert healthy.vcrPassed "the health URL should be checked on the deployment node"
            redirected <- verify "/redirect" statusOnly
            assert (not redirected.vcrPassed && redirected.vcrHttpStatus == Just 302)
                "a redirect to the healthy old site must not pass the destination check"
            assert (any (T.isInfixOf "the final URL") redirected.vcrFailures)
                "a rejected redirect should explain how to update the health URL"
            let verifyHead constraints = firstResult <$> runEnvVerification "new-node.hosting.test"
                    (mkSpecWithRequest mkRequest{vrMethod = httpMethod "HEAD", vrPath = "/large"} constraints)
            headResponse <- verifyHead statusOnly
            assert (headResponse.vcrPassed && headResponse.vcrHttpStatus == Just 200)
                "HEAD should pass even when the corresponding GET body is larger than 1 MiB"
            headBody <- verifyHead (StdoutRegexMustMatch "Content-Length" : statusOnly)
            assert (not headBody.vcrPassed && headBody.vcrHttpStatus == Just 200)
                "HEAD response headers must not be passed to the body constraint"
            let oversized = mkSpecWithRequest mkRequest{vrPath = "/large"} (AllowNonZeroExitStatus True : statusOnly)
                next = mkSpecWithRequest mkRequest{vrPath = "/ready"} statusOnly
            results <- runEnvVerification "new-node.hosting.test" oversized{evChecks = oversized.evChecks <> next.evChecks}
            case results of
                [limited, following] -> do
                    assert (not limited.vcrPassed && limited.vcrHttpStatus == Just 200
                        && any (T.isInfixOf "1 MiB") limited.vcrFailures)
                        "an oversized response cut off inside a UTF-8 character must report the size limit"
                    assert following.vcrPassed "a check after the oversized response should still run"
                _ -> fail "Expected results for both checks."
            seen <- readIORef requests
            assert (seen == ["GET http://old.example.test/ready HTTP/1.1", "GET /ready HTTP/1.1",
                "GET /redirect HTTP/1.1", "HEAD /large HTTP/1.1", "HEAD /large HTTP/1.1",
                "GET /large HTTP/1.1", "GET /ready HTTP/1.1"])
                "the verifier should make one request per check"

            let checkProxyError url category = do
                    setEnv "http_proxy" url
                    invalid <- verify "/ready" statusOnly
                    let failures = T.unlines invalid.vcrFailures
                    assert (not invalid.vcrPassed && category `T.isInfixOf` failures
                        && all (\credential -> not (credential `T.isInfixOf` failures)) ["proxy-user", "proxy-password"])
                        "a malformed proxy URL should report the cause without disclosing credentials"
            checkProxyError "http://proxy-user:proxy-password@proxy.example.test:invalid" "invalid proxy syntax"
            checkProxyError ("unsupported://proxy-user:proxy-password" <> replicate 512 'x' <> "@proxy.example.test:80")
                "unsupported proxy scheme"
  where
    serve listener requests = do
        (socket, _) <- Socket.accept listener
        bracket (Socket.socketToHandle socket ReadWriteMode) hClose $ \connection -> do
            hSetBuffering connection NoBuffering
            let line = BSC.dropWhileEnd (== '\r') <$> BSC.hGetLine connection
                headers = do
                    header <- line
                    unless (BSC.null header) headers
                send = BSC.hPutStr connection
            firstLine <- line
            headers
            request <- if firstLine == "CONNECT new-node.hosting.test:80 HTTP/1.1"
                then do
                    send "HTTP/1.1 200 Connection established\r\n\r\n"
                    request <- line
                    headers
                    pure request
                else pure firstLine
            modifyIORef' requests (<> [request])
            case request of
                "GET /redirect HTTP/1.1" ->
                    send "HTTP/1.1 302 Found\r\nLocation: http://old.example.test/ready\r\nContent-Length: 0\r\n\r\n"
                "HEAD /large HTTP/1.1" ->
                    send "HTTP/1.1 200 OK\r\nContent-Length: 2097152\r\n\r\n"
                "GET /large HTTP/1.1" ->
                    send ("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n"
                        <> BSC.replicate (1024 * 1024 - 1) 'x' <> TE.encodeUtf8 "é" <> BSC.replicate 2048 'x')
                        `catchIOError` \err -> unless (isResourceVanishedError err) (ioError err)
                _ -> send "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nready"

firstResult :: [a] -> a
firstResult results =
    case results of
        (x : _) -> x
        [] -> error "expected at least one verification result"

asObject :: A.Value -> KM.KeyMap A.Value
asObject value =
    case value of
        A.Object obj -> obj
        _ -> error "expected JSON object"
