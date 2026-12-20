{-# LANGUAGE ImportQualifiedPost #-}
{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.DeployVerification (
    NodeConnection (..),
    PlanConnections,
    parseConnections,
    readConnections,
    connectionDomain,
    connectionUser,
    connectionNodes,
    nodeConnectionFor,
    TargetHostSource (..),
    TlsMode (..),
    VerificationScheme (..),
    HttpMethod,
    VerificationRequest (..),
    VerificationConstraint (..),
    VerificationCheck,
    mkVerificationCheck,
    EnvVerificationSpec (..),
    VerificationCheckResult (..),
    defaultEnvVerificationSpec,
    parseEnvVerificationSpec,
    verificationSettingsErrors,
    verificationSettingsWarnings,
    runEnvVerification,
    runEnvVerificationWith,
    canonicalNodeHostname,
) where

import Control.Concurrent.Async (withAsync, wait)
import Control.Exception (AllocationLimitExceeded, bracket_, evaluate, try)
import Control.Monad (forM)
import Data.Aeson ((.!=), (.:), (.:?), (.:!))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (JSONPathElement (Index, Key), Parser, parseEither, (<?>))
import Data.ByteString.Char8 qualified as BSC
import Data.Char (digitToInt, isAlphaNum, isAscii, isControl, isDigit)
import Data.List (foldl')
import Data.Maybe (catMaybes, fromMaybe)
import Data.Scientific (toBoundedInteger)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Foreign.C.Types (CLong)
import GHC.Conc (disableAllocationLimit, enableAllocationLimit, setAllocationCounter)
import System.Exit (ExitCode (..))
import Text.Regex.TDFA qualified as Regex
import Text.Regex.TDFA.Pattern qualified as RegexPattern
import Text.Regex.TDFA.ReadRegex qualified as RegexParser
import Text.Regex.TDFA.TDFA qualified as RegexCompiler
import Text.Regex.TDFA.Text ()
import Turtle qualified as Sh
import Turtle.Bytes qualified as ShBytes

data NodeConnection = NodeConnection
    { hostname :: Text
    , sshOpts :: [Text]
    }
    deriving (Eq, Show)

{- | Hostname for deploy verification only.
  Should not be used to verify DNS record correctness.
-}
canonicalNodeHostname :: Text -> Text -> Text
canonicalNodeHostname hostenvHostname nodeName =
    nodeName <> "." <> hostenvHostname

-- Parse every override before contacting any server. Only omitted settings
-- may use the provider defaults, including for migration source nodes.
data PlanConnections = PlanConnections Text Text (KM.KeyMap NodeConnection)
    deriving (Eq, Show)

connectionDomain :: PlanConnections -> Text
connectionDomain (PlanConnections domain _ _) = domain

connectionUser :: PlanConnections -> Text
connectionUser (PlanConnections _ user _) = user

connectionNodes :: PlanConnections -> [Text]
connectionNodes (PlanConnections _ _ connections) = map K.toText (KM.keys connections)

nodeConnectionFor :: PlanConnections -> Text -> NodeConnection
nodeConnectionFor (PlanConnections domain _ connections) node =
    fromMaybe (NodeConnection (canonicalNodeHostname domain node) []) (KM.lookup (K.fromText node) connections)

parseConnections :: A.Object -> Parser PlanConnections
parseConnections settings = do
    domain <- settings .: "hostenvHostname" >>= required "hostenvHostname"
    user <- settings .:! "deployUser" .!= "deploy" >>= required "deployUser"
    raw <- settings .:! "nodeConnections" .!= KM.empty
    connections <- KM.traverseWithKey (parseNode domain) raw <?> Key "nodeConnections"
    pure (PlanConnections domain user connections)
  where
    parseNode domain key value = A.withObject "SSH connection" parse value <?> Key key
      where
        parse o = do
            hostname <- o .:! "hostname" .!= canonicalNodeHostname domain (K.toText key) >>= required "hostname"
            NodeConnection hostname <$> o .:! "sshOpts" .!= []
    required field value
        | T.null (T.strip value) = fail ("Missing " <> field)
        | otherwise = pure value

readConnections :: Text -> A.Object -> Either Text PlanConnections
readConnections source settings = case parseEither parseConnections settings of
    Left err -> Left ("Could not read SSH settings in " <> source <> ". " <> T.pack err <>
        ". Correct the provider configuration and regenerate the plan.")
    Right connections -> Right connections

data TargetHostSource
    = TargetNodeConnectionHost
    deriving (Eq, Show)

instance A.FromJSON TargetHostSource where
    parseJSON = A.withText "TargetHostSource" $ \value ->
        case value of
            "nodeConnectionHost" -> pure TargetNodeConnectionHost
            _ -> fail ("Unknown targetHostSource value: " <> T.unpack value)

data TlsMode
    = TlsStrict
    | TlsInsecure
    deriving (Eq, Show)

instance A.FromJSON TlsMode where
    parseJSON = A.withText "TlsMode" $ \value ->
        case value of
            "strict" -> pure TlsStrict
            "insecure" -> pure TlsInsecure
            _ -> fail ("Unknown tlsMode value: " <> T.unpack value)

newtype HttpMethod = HttpMethod Text
    deriving (Eq, Show)

instance A.FromJSON HttpMethod where
    parseJSON = A.withText "HTTP method" $ \method ->
        if not (T.null method) && T.all tokenCharacter method
            then pure (HttpMethod method)
            else fail "Set request.method to a single HTTP method, such as GET or HEAD."
      where
        tokenCharacter c = isAscii c && (isAlphaNum c || c `elem` ("!#$%&'*+-.^_`|~" :: String))

data VerificationRequest = VerificationRequest
    { vrVirtualHost :: Text
    , vrScheme :: VerificationScheme
    , vrPath :: Text
    , vrMethod :: HttpMethod
    , vrTargetHostSource :: TargetHostSource
    , vrFollowRedirects :: Bool
    , vrTimeoutSeconds :: Int
    , vrTlsMode :: TlsMode
    }
    deriving (Eq, Show)

instance A.FromJSON VerificationRequest where
    parseJSON = A.withObject "VerificationRequest" $ \o -> do
        virtualHost <- o .: "virtualHost"
        scheme <- o .:? "scheme" .!= CheckHttp
        path <- o .:? "path" .!= "/"
        method <- o .:? "method" .!= HttpMethod "GET"
        targetHostSource <- o .:? "targetHostSource" .!= TargetNodeConnectionHost
        followRedirects <- o .:? "followRedirects" .!= False
        timeoutSeconds <- o .:? "timeoutSeconds" .!= 15
        tlsMode <- o .:? "tlsMode" .!= TlsStrict
        pure
            VerificationRequest
                { vrVirtualHost = virtualHost
                , vrScheme = scheme
                , vrPath = path
                , vrMethod = method
                , vrTargetHostSource = targetHostSource
                , vrFollowRedirects = followRedirects
                , vrTimeoutSeconds = timeoutSeconds
                , vrTlsMode = tlsMode
                }

data VerificationScheme = CheckHttp | CheckHttps
    deriving (Eq, Show)

instance A.FromJSON VerificationScheme where
    parseJSON = A.withText "VerificationScheme" $ \scheme ->
        case scheme of
            "http" -> pure CheckHttp
            "https" -> pure CheckHttps
            _ -> fail "Set request.scheme to http or https."

data VerificationConstraint
    = AllowNonZeroExitStatus Bool
    | SkipStdoutRegexOnRedirect Bool
    | StdoutRegexMustMatch Text
    | StderrRegexMustNotMatch Text
    | MinHttpStatus Int
    | MaxHttpStatus Int
    deriving (Eq, Show)

instance A.FromJSON VerificationConstraint where
    parseJSON = A.withObject "VerificationConstraint" $ \o -> do
        rule <- o .: "rule"
        value <- o .: "value"
        case rule of
            "allowNonZeroExitStatus" ->
                case value of
                    A.Bool b -> pure (AllowNonZeroExitStatus b)
                    _ -> fail "allowNonZeroExitStatus must be a Boolean value"
            "skipStdoutRegexOnRedirect" ->
                case value of
                    A.Bool b -> pure (SkipStdoutRegexOnRedirect b)
                    _ -> fail "skipStdoutRegexOnRedirect must be a Boolean value"
            "stdoutRegexMustMatch" ->
                case value of
                    A.String t -> pure (StdoutRegexMustMatch t)
                    _ -> fail "stdoutRegexMustMatch must be a regular-expression string"
            "stderrRegexMustNotMatch" ->
                case value of
                    A.String t -> pure (StderrRegexMustNotMatch t)
                    _ -> fail "stderrRegexMustNotMatch must be a regular-expression string"
            "minHttpStatus" ->
                case value of
                    A.Number n | Just i <- toBoundedInteger n -> pure (MinHttpStatus i)
                    _ -> fail "minHttpStatus must be an integer"
            "maxHttpStatus" ->
                case value of
                    A.Number n | Just i <- toBoundedInteger n -> pure (MaxHttpStatus i)
                    _ -> fail "maxHttpStatus must be an integer"
            _ -> fail ("Unknown verification constraint: " <> T.unpack rule)

data HttpStatusRange = HttpStatusRange (Maybe Int) (Maybe Int)
    deriving (Eq, Show)

data RegexConstraint
    = StdoutMustMatch Text [Regex.Regex]
    | StderrMustNotMatch Text [Regex.Regex]

data VerificationCheck = VerificationCheck
    { vcName :: Text
    , vcRequest :: VerificationRequest
    , vcStatusRange :: HttpStatusRange
    , vcAllowNonZeroExitStatus :: Bool
    , vcSkipStdoutRegexOnRedirect :: Bool
    , vcRegexConstraints :: [RegexConstraint]
    , vcWarnings :: [Text]
    }

instance A.FromJSON VerificationCheck where
    parseJSON = A.withObject "VerificationCheck" $ \o -> do
        name <- o .:? "name" .!= "verification-check"
        checkType <- o .:? "type" .!= "httpHostHeaderCurl"
        request <- o .: "request"
        constraints <- o .:? "constraints" .!= []
        either (fail . T.unpack) pure (mkVerificationCheck name checkType request constraints)

mkVerificationCheck :: Text -> Text -> VerificationRequest -> [VerificationConstraint] -> Either Text VerificationCheck
mkVerificationCheck name checkType request constraints
    | Just reason <- requestSettingsError checkType request = Left reason
    | max 100 (fromMaybe 100 lower) > min 599 (fromMaybe 599 upper) =
        Left "Set minHttpStatus and maxHttpStatus so the range includes at least one HTTP status from 100 to 599."
    | otherwise = do
        (regexConstraints, warnings) <- unzip <$> traverse compileRegexConstraint constraints
        pure VerificationCheck
            { vcName = name
            , vcRequest = request
            , vcStatusRange = HttpStatusRange lower upper
            , vcAllowNonZeroExitStatus = resolveAllowNonZero constraints
            , vcSkipStdoutRegexOnRedirect = resolveSkipStdoutRegex constraints
            , vcRegexConstraints = catMaybes regexConstraints
            , vcWarnings = concat warnings
            }
  where
    lower = case [status | MinHttpStatus status <- constraints] of
        [] -> Nothing
        statuses -> Just (maximum statuses)
    upper = case [status | MaxHttpStatus status <- constraints] of
        [] -> Nothing
        statuses -> Just (minimum statuses)

compileRegexConstraint :: VerificationConstraint -> Either Text (Maybe RegexConstraint, [Text])
compileRegexConstraint constraint = case constraint of
    StdoutRegexMustMatch pattern ->
        compile StdoutMustMatch "stdoutRegexMustMatch" pattern
    StderrRegexMustNotMatch pattern ->
        compile StderrMustNotMatch "stderrRegexMustNotMatch" pattern
    _ -> Right (Nothing, [])
  where
    compile constructor rule pattern
        | T.any (== '\0') pattern = Left (withRule "Remove null characters from the regular expression.")
        | otherwise = do
            alternatives <- traverse (parseLine withRule) (T.splitOn "\n" pattern)
            _ <- either (Left . withRule) Right (checkedRegexSize (sum (map fst alternatives)))
            let (parsed, shorthand) = unzip (map snd alternatives)
            let regexes = [RegexCompiler.patternToRegex syntax Regex.defaultCompOpt Regex.defaultExecOpt | syntax <- parsed]
            let warnings = map (withRule . shorthandWarning) (Set.toList (Set.unions shorthand))
            pure (Just (constructor pattern regexes), warnings)
      where
        withRule reason = rule <> ". " <> reason
    parseLine withRule pattern = do
        -- An empty pattern matches any line. TDFA spells that as ().
        let expression = if T.null pattern then "()" else T.unpack pattern
        shorthand <- either (Left . withRule) Right (scanRegexSource expression)
        case RegexParser.parseRegex expression of
            Left reason -> Left (withRule ("Invalid regular expression. " <> T.pack (show reason)))
            Right parsed@(syntax, _) -> do
                size <- either (Left . withRule) Right (regexSize syntax)
                pure (size, (parsed, shorthand))

data RegexShorthand = UnboundedShorthand | BoundedShorthand
    deriving (Eq, Ord)

shorthandWarning :: RegexShorthand -> Text
shorthandWarning shorthand =
    message <> " See https://hackage-content.haskell.org/package/regex-tdfa-1.3.2.5/docs/Text-Regex-TDFA.html"
  where
    message = case shorthand of
        UnboundedShorthand -> "{,} matches literal text in regex-tdfa. Use * to match zero or more repetitions."
        BoundedShorthand -> "Regex forms such as {,2} match literal text in regex-tdfa. Use {0,2} to match zero to two repetitions."

-- Check counts before TDFA reads them as Ints or expands ranges into sets.
scanRegexSource :: String -> Either Text (Set.Set RegexShorthand)
scanRegexSource = scan
  where
    scan ('\\' : _ : rest) = scan rest
    scan ('[' : '^' : rest) = afterBracket rest >>= scan
    scan ('[' : rest) = afterBracket rest >>= scan
    scan ('{' : ',' : rest)
        | (upper, '}' : suffix) <- span isDigit rest =
            Set.insert (if null upper then UnboundedShorthand else BoundedShorthand) <$> scan suffix
    scan ('{' : rest)
        | (lower, afterLower) <- span isDigit rest, not (null lower) =
            case afterLower of
                '}' : suffix -> checkCount lower >> scan suffix
                ',' : afterComma
                    | (upper, '}' : suffix) <- span isDigit afterComma ->
                        checkCount lower >> checkCount upper >> scan suffix
                _ -> scan afterLower
    scan (_ : rest) = scan rest
    scan [] = Right Set.empty

    checkCount digits
        | foldl' addDigit 0 digits > maxRegexRepetitions = Left regexSizeError
        | otherwise = Right ()
    addDigit count digit = min (maxRegexRepetitions + 1) (count * 10 + digitToInt digit)

    afterBracket (']' : rest) = endBracket 1 rest
    afterBracket (':' : rest)
        | (name, ':' : ']' : _) <- span (\c -> c /= ':' && c /= ']') rest
        , not (null (RegexPattern.decodeCharacterClass (RegexPattern.PatternSetCharacterClass name))) = Left malformedClassError
    afterBracket rest = endBracket 0 rest
    endBracket size ('[' : delimiter : rest)
        | delimiter `elem` (":.=" :: String) =
            case span (\c -> c /= delimiter && c /= ']') rest of
                (name, closing : ']' : suffix) | closing == delimiter && not (null name) ->
                    advanceBracket size 1 suffix
                _ | delimiter == ':' -> Left malformedClassError
                  | otherwise -> Left "Malformed collating element or equivalence class. List the characters to match in brackets."
    endBracket size (start : '-' : end : rest)
        | start /= ']' && end /= ']' = advanceBracket size (max 0 (fromEnum end - fromEnum start + 1)) rest
    endBracket _ (']' : rest) = Right rest
    endBracket size (_ : rest) = advanceBracket size 1 rest
    endBracket _ [] = Right []
    advanceBracket size next rest = do
        total <- checkedRegexSize (size + next)
        endBracket total rest
    malformedClassError = "Malformed character class. Use [:name:] inside brackets, for example [[:digit:]]."

-- TDFA copies the repeated expression before building its matcher.
-- Count those copies, including nested repetitions, before compiling it.
regexSize :: RegexPattern.Pattern -> Either Text Int
regexSize syntax = case syntax of
    RegexPattern.PEscape _ c | c >= '1' && c <= '9' ->
        Left "Backreferences such as \\1 are unsupported. Rewrite the regular expression without references to captured groups."
    RegexPattern.PEscape _ c | Just replacement <- lookup c characterClassEscapes ->
        Left ("Replace the unsupported escape \\" <> T.singleton c <> " with " <> replacement <> ".")
    RegexPattern.PAny _ chars -> bracketSize chars
    RegexPattern.PAnyNot _ chars -> bracketSize chars
    RegexPattern.PGroup _ inner -> repeatedSize 1 inner
    RegexPattern.POr alternatives -> checkedRegexSize . (1 +) . sum =<< traverse regexSize alternatives
    RegexPattern.PConcat parts -> checkedRegexSize . (1 +) . sum =<< traverse regexSize parts
    RegexPattern.PQuest inner -> repeatedSize 1 inner
    RegexPattern.PPlus inner -> repeatedSize 2 inner
    RegexPattern.PStar _ inner -> repeatedSize 1 inner
    RegexPattern.PBound lower upper inner
        | lower < 0 || lower > maxRegexRepetitions || maybe False (\n -> n < lower || n > maxRegexRepetitions) upper -> Left regexSizeError
        | otherwise -> repeatedSize (fromMaybe (lower + 1) upper) inner
    _ -> Right 1
  where
    characterClassEscapes = [('s', "[[:space:]]"), ('S', "[^[:space:]]"), ('w', "[[:word:]]"), ('W', "[^[:word:]]")]
    bracketSize chars@(RegexPattern.PatternSet _ classes collating equivalence)
        | not (null collating) || not (null equivalence) =
            Left "Collating elements and equivalence classes are unsupported. List the characters to match in brackets."
        | otherwise = case filter (null . RegexPattern.decodeCharacterClass) (maybe [] Set.toList classes) of
            RegexPattern.PatternSetCharacterClass name : _ ->
                Left ("Unknown character class [:" <> T.pack name <> ":]. Check its spelling in the regular expression.")
            [] -> checkedRegexSize (1 + Set.size (RegexPattern.decodePatternSet chars))
    repeatedSize copies inner = do
        _ <- checkedRegexSize copies
        innerSize <- regexSize inner
        checkedRegexSize (1 + copies * innerSize)

checkedRegexSize :: Int -> Either Text Int
checkedRegexSize size
    | size > maxRegexSize = Left regexSizeError
    | otherwise = Right size

maxRegexSize :: Int
maxRegexSize = 4096

maxRegexRepetitions :: Int
maxRegexRepetitions = 128

regexSizeError :: Text
regexSizeError = "The regular expression is too large after expanding repetitions or character ranges. Use smaller counts or narrower ranges."

data EnvVerificationSpec = EnvVerificationSpec
    { evEnable :: Bool
    , evEnforce :: Bool
    , evChecks :: [Either (Text, Text) VerificationCheck]
    }

instance A.FromJSON EnvVerificationSpec where
    parseJSON = A.withObject "EnvVerificationSpec" $ \o -> do
        enable <- o .:? "enable" .!= True
        enforce <- o .:? "enforce" .!= True
        checks <- o .:? "checks" .!= []
        pure
            EnvVerificationSpec
                { evEnable = enable
                , evEnforce = enforce
                , evChecks = zipWith parseCheck [0 ..] checks
                }
      where
        parseCheck index raw =
            case parseEither (\value -> A.parseJSON value <?> Index index <?> Key "checks" <?> Key "deploymentVerification") raw of
                Left err -> Left (checkName raw, T.pack err)
                Right check -> Right check
        checkName (A.Object o) | Just (A.String name) <- KM.lookup "name" o = name
        checkName _ = "verification-check"

data VerificationCheckResult = VerificationCheckResult
    { vcrName :: Text
    , vcrPassed :: Bool
    , vcrHttpStatus :: Maybe Int
    , vcrFailures :: [Text]
    }
    deriving (Eq, Show)

defaultEnvVerificationSpec :: EnvVerificationSpec
defaultEnvVerificationSpec =
    EnvVerificationSpec
        { evEnable = True
        , evEnforce = True
        , evChecks = []
        }

parseEnvVerificationSpec :: KM.KeyMap A.Value -> Either Text EnvVerificationSpec
parseEnvVerificationSpec envObj =
    case KM.lookup (K.fromString "deploymentVerification") envObj of
        Nothing -> Right defaultEnvVerificationSpec
        Just raw ->
            case parseEither (\value -> A.parseJSON value <?> Key "deploymentVerification") raw of
                Left err -> Left (T.pack err)
                Right parsed -> Right parsed

type CurlRunner = [Text] -> IO (ExitCode, BSC.ByteString, BSC.ByteString)

runEnvVerification :: Text -> EnvVerificationSpec -> IO [VerificationCheckResult]
runEnvVerification targetHost spec =
    runEnvVerificationWith (\args -> ShBytes.procStrictWithErr "curl" args Sh.empty) targetHost spec

runEnvVerificationWith :: CurlRunner -> Text -> EnvVerificationSpec -> IO [VerificationCheckResult]
runEnvVerificationWith runCurl targetHost spec =
    forM spec.evChecks $ \entry -> case entry of
        Left (name, reason) -> pure (VerificationCheckResult name False Nothing [reason])
        Right check -> runOneCheck runCurl targetHost check

statusMarker :: Text
statusMarker = "__HOSTENV_PROVIDER_HTTP_STATUS__:"

verificationSettingsErrors :: EnvVerificationSpec -> [Text]
verificationSettingsErrors spec =
    [name <> ". " <> reason | spec.evEnable, Left (name, reason) <- spec.evChecks]

verificationSettingsWarnings :: EnvVerificationSpec -> [Text]
verificationSettingsWarnings spec =
    [check.vcName <> ". " <> warning | spec.evEnable, Right check <- spec.evChecks, warning <- check.vcWarnings]

requestSettingsError :: Text -> VerificationRequest -> Maybe Text
requestSettingsError checkType request
    | checkType /= "httpHostHeaderCurl" = Just ("Unsupported verification check type: " <> checkType)
    | request.vrFollowRedirects =
        Just "This check uses the old redirect setting. Update the project's Hostenv input. For a custom check, remove request.followRedirects and request.maxRedirects and set the final scheme, hostname and path."
    | not (validVirtualHost request.vrVirtualHost) =
        Just "Set request.virtualHost to a DNS name or IPv4 address without a port."
    | T.any (== ' ') request.vrPath =
        Just "Replace spaces in request.path with %20."
    | T.any isControl request.vrPath =
        Just "Remove control characters from request.path."
    | request.vrTimeoutSeconds <= 0 = Just "Set request.timeoutSeconds to a positive number of seconds."
    | request.vrTimeoutSeconds > maxTimeoutSeconds =
        Just "The verification timeout is too large for curl. Set request.timeoutSeconds to a shorter duration in seconds, such as 15."
    | otherwise = Nothing

maxTimeoutSeconds :: Int
-- Curl's secs2ms parser leaves room for fractional seconds before converting to milliseconds.
maxTimeoutSeconds = fromIntegral ((maxBound :: CLong) `div` 1000 - 1)

validVirtualHost :: Text -> Bool
validVirtualHost name =
    T.length hostname <= 253 && all validLabel (T.splitOn "." hostname)
  where
    hostname = fromMaybe name (T.stripSuffix "." name)
    validLabel label =
        case (T.uncons label, T.unsnoc label) of
            (Just (first, _), Just (_, lastChar)) ->
                T.length label <= 63
                    && asciiAlnum first
                    && asciiAlnum lastChar
                    && T.all (\c -> asciiAlnum c || c == '-') label
            _ -> False
    asciiAlnum c = isAscii c && isAlphaNum c

validConnectionHost :: Text -> Bool
validConnectionHost name =
    not (T.null name) && T.all (\c -> isAscii c && (isAlphaNum c || c `elem` (".-_" :: String))) name

runOneCheck :: CurlRunner -> Text -> VerificationCheck -> IO VerificationCheckResult
runOneCheck runCurl targetHost check
    | not (validConnectionHost targetHost) =
        pure (result Nothing ["The deployment node hostname is invalid. Check the provider's node name and Hostenv hostname."])
    | otherwise = do
        (code, out, err) <- runCurl (buildCurlArgs targetHost check.vcRequest)
        let (body, status) = parseCurlOutput out
        let diagnostics = decode err
            transportFailures = noResponse code : curlDiagnostics diagnostics
            constraints = case status of
                Nothing ->
                    transportFailures <> concat
                        [checkStderrRegex diagnostics pattern regexes | StderrMustNotMatch pattern regexes <- check.vcRegexConstraints]
                Just httpStatus -> evaluateConstraints code httpStatus (decode body) diagnostics check
        failures <- case code of
            ExitFailure 63 -> pure ["The response exceeded the 1 MiB limit. Choose a check path that returns a smaller response."]
            _ | null check.vcRegexConstraints -> pure constraints
              | otherwise -> do
                    bounded <- enforceRegexAllocationLimit constraints
                    pure $ case bounded of
                        Right () -> constraints
                        Left _ -> "The regular expression check used too much memory. Simplify the pattern or choose a check path that returns a smaller response."
                            : [detail | status == Nothing, detail <- transportFailures]
        let redirectHint =
                [ "The health URL returned a redirect. Set request.scheme, request.virtualHost and request.path to the final URL. See 'Deployment health checks' in docs/provider-reference.md."
                | not (null failures)
                , Just responseStatus <- [status]
                , responseStatus `elem` [301, 302, 303, 307, 308]
                , code /= ExitFailure 63
                ]
        pure (result status (failures <> redirectHint))
  where
    decode = TE.decodeUtf8With lenientDecode
    result status failures = VerificationCheckResult check.vcName (null failures) status failures
    noResponse (ExitFailure 28) = "The verification check timed out."
    noResponse (ExitFailure code) =
        "The check received no HTTP response from " <> targetHost <> " (curl exit " <> T.pack (show code) <> ")."
    noResponse ExitSuccess = "The check received no HTTP response from " <> targetHost <> "."

enforceRegexAllocationLimit :: [Text] -> IO (Either AllocationLimitExceeded ())
enforceRegexAllocationLimit failures =
    withAsync (try (bracket_ enable disableAllocationLimit (evaluate (length failures) >> pure ()))) wait
  where
    -- Force all matches on a thread with its own allocation counter.
    enable = setAllocationCounter (128 * 1024 * 1024) >> enableAllocationLimit

curlDiagnostics :: Text -> [Text]
curlDiagnostics diagnostics
    -- Curl prints the configured proxy URL in these errors. It can truncate
    -- the URL in the middle of the credentials, so keep just the diagnosis.
    | "Unsupported proxy syntax in " `T.isInfixOf` diagnostics =
        ["Curl reported invalid proxy syntax. Check the proxy URL in your environment."]
    | "Unsupported proxy scheme for " `T.isInfixOf` diagnostics =
        ["Curl reported an unsupported proxy scheme. Check the proxy URL in your environment."]
    | otherwise = [cleaned | not (T.null cleaned)]
  where
    cleaned = T.unwords (T.words (T.filter (\c -> not (isControl c) || c `elem` ("\t\r\n" :: String)) diagnostics))

buildCurlArgs :: Text -> VerificationRequest -> [Text]
buildCurlArgs targetHost request =
    [ "--disable"
    , "--globoff"
    , "--silent"
    , "--show-error"
    , "--header"
    , "Host: " <> request.vrVirtualHost
    , "--connect-timeout"
    , "5"
    , "--max-time"
    , T.pack (show request.vrTimeoutSeconds)
    , "--connect-to"
    , "::" <> targetHost <> ":" <> port
    ]
        <> methodArgs <> tlsArgs
        <> ["--write-out", "\n" <> statusMarker <> "%{http_code}\n", "--", requestUrl]
  where
    requestPath =
        if T.null request.vrPath
            then "/"
            else
                if T.isPrefixOf "/" request.vrPath
                    then request.vrPath
                    else "/" <> request.vrPath
    (scheme, port) = case request.vrScheme of
        CheckHttp -> ("http", "80")
        CheckHttps -> ("https", "443")
    requestUrl = scheme <> "://" <> request.vrVirtualHost <> requestPath
    HttpMethod requestMethod = request.vrMethod
    methodArgs = case T.toUpper requestMethod of
        "HEAD" -> ["--head", "--output", "/dev/null"]
        method -> ["--request", method, "--max-filesize", "1048576"]
    tlsArgs = case request.vrTlsMode of
        TlsStrict -> []
        TlsInsecure -> ["--insecure"]

parseCurlOutput :: BSC.ByteString -> (BSC.ByteString, Maybe Int)
parseCurlOutput output =
    case BSC.stripPrefix marker footer >>= BSC.stripSuffix "\n" of
        Just digits | BSC.length digits == 3 && BSC.all isDigit digits ->
            (body, if digits == "000" then Nothing else Just (read (BSC.unpack digits)))
        _ -> (output, Nothing)
  where
    marker = TE.encodeUtf8 ("\n" <> statusMarker)
    -- Curl appends the marker, three status digits and a newline.
    (body, footer) = BSC.splitAt (BSC.length output - BSC.length marker - 4) output

evaluateConstraints :: ExitCode -> Int -> Text -> Text -> VerificationCheck -> [Text]
evaluateConstraints exitCode httpStatus stdoutText stderrText check =
    exitFailures <> checkHttpStatus httpStatus check.vcStatusRange <> concatMap checkRegex check.vcRegexConstraints
  where
    exitFailures = case exitCode of
        ExitFailure code | not check.vcAllowNonZeroExitStatus -> ["curl exited with status " <> T.pack (show code)]
        _ -> []
    skipStdoutRegex = check.vcSkipStdoutRegexOnRedirect && httpStatus >= 300 && httpStatus <= 399
    checkRegex (StdoutMustMatch pattern regexes) =
        ["Standard output did not match the regular expression: " <> pattern | not skipStdoutRegex, not (matchesLine regexes stdoutText)]
    checkRegex (StderrMustNotMatch pattern regexes) = checkStderrRegex stderrText pattern regexes

checkStderrRegex :: Text -> Text -> [Regex.Regex] -> [Text]
checkStderrRegex stderrText pattern regexes =
    ["Standard error matched a forbidden regular expression: " <> pattern | matchesLine regexes stderrText]

matchesLine :: [Regex.Regex] -> Text -> Bool
matchesLine regexes = any (\line -> any (`Regex.matchTest` line) regexes) . T.lines

resolveAllowNonZero :: [VerificationConstraint] -> Bool
resolveAllowNonZero constraints =
    case [value | AllowNonZeroExitStatus value <- constraints] of
        [] -> False
        values -> last values

resolveSkipStdoutRegex :: [VerificationConstraint] -> Bool
resolveSkipStdoutRegex constraints =
    case [value | SkipStdoutRegexOnRedirect value <- constraints] of
        [] -> False
        values -> last values

checkHttpStatus :: Int -> HttpStatusRange -> [Text]
checkHttpStatus status (HttpStatusRange lower upper) =
    [ prefix <> " is below minimum " <> T.pack (show minimumStatus)
    | Just minimumStatus <- [lower], status < minimumStatus
    ] <> [ prefix <> " is above maximum " <> T.pack (show maximumStatus)
         | Just maximumStatus <- [upper], status > maximumStatus
         ]
  where
    prefix = "HTTP status " <> T.pack (show status)
