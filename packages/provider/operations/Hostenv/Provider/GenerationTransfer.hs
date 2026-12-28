{-# LANGUAGE DeriveGeneric #-}
-- | A provider profile is a set of numbered roots and a selection. Replaying
-- publications would renumber the roots and could discard later reservations.
module Hostenv.Provider.GenerationTransfer
    ( Manifest, Description(..), describe, reviewedManifest, selection, capture, releaseTemporary, paths, proposal, restore, verifySelection, select, checkSource, revisions, copy
    ) where

import Control.Monad (forM, forM_, unless, void, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.List (nub, sort)
import Data.Maybe (catMaybes)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import GHC.Generics (Generic)
import Hostenv.Provider.Decision (Plan(..))
import Hostenv.Provider.Generation qualified as G
import Hostenv.Provider.ProjectUpdates
import Hostenv.Provider.Reservations qualified as Reservations
import System.Directory qualified as Dir
import System.FilePath ((</>), isAbsolute, takeFileName, takeDirectory)

-- The move records the exact store objects. The inputs object holds the
-- review itself, including the selection whose source we must also copy.
data Review = Review {store :: FilePath, selected :: Maybe FilePath, inputs :: FilePath}
    deriving (Eq, Show, Generic)
instance A.FromJSON Review
instance A.ToJSON Review

data Manifest = Manifest
    { numbered :: [(Integer,FilePath)]
    , selected :: Maybe Integer
    , preparations :: [Review]
    , required :: [FilePath]
    , proposed :: FilePath
    , starting :: [(FilePath,Maybe Text)]
    } deriving (Eq,Show,Generic)
instance A.FromJSON Manifest
instance A.ToJSON Manifest

-- Preserve the order of the numbered links, prepared inputs and starting
-- files when storing a review. The selected number must name a retained link.
data Description = Description
    { links :: [(Integer, FilePath)]
    , current :: Maybe Integer
    , reviews :: [(FilePath, Maybe FilePath, FilePath)]
    , waiting :: [FilePath]
    , generation :: FilePath
    , files :: [(FilePath, Maybe Text)]
    }

describe :: Manifest -> Description
describe m = Description m.numbered m.selected
    [(r.store,r.selected,r.inputs) | r <- m.preparations] m.required m.proposed m.starting

reviewedManifest :: Description -> Maybe Manifest
reviewedManifest d = do
    let numbers = map fst d.links
        distinct xs = nub xs == xs
        m = Manifest d.links d.current [Review store selected inputs | (store,selected,inputs) <- d.reviews]
              d.waiting d.generation d.files
    unless (numbers == reverse (sort (nub numbers)) && all (>0) numbers &&
            maybe True (`elem` numbers) d.current && distinct (map fst d.files) &&
            distinct d.waiting && distinct [s | (s,_,_) <- d.reviews] &&
            all isAbsolute (paths m <> [i | (_,_,i) <- d.reviews])) Nothing
    pure m

proposal :: Manifest -> FilePath
proposal m = m.proposed

paths :: Manifest -> [FilePath]
paths m = nub (m.proposed : map snd m.numbered <> m.required <>
    concat [[p.store] <> catMaybes [p.selected] | p <- m.preparations])

revisions :: Manifest -> Planning [Text]
revisions m = nub . catMaybes <$> traverse (G.providerRevision . Just) (paths m)

selection :: FilePath -> Planning (Maybe Integer)
selection root = do
    -- During the first switch the numbered link can precede the selection.
    exists <- lift (pathIsLink (G.profile root))
    occupied <- lift (Dir.doesPathExist (G.profile root))
    selected <- if exists || occupied then G.current root else pure Nothing
    forM selected $ \store -> do
        link <- io "Read the selected provider-plan link" (Dir.getSymbolicLinkTarget (G.profile root))
        let name = takeFileName link
        target <- G.canonical (root </> name)
        case G.generationNumber name of
            Just n | target == store && (link == name || link == root </> name) -> pure n
            _ -> throwE "Check provider-plan. It must select one of the numbered generation links in this profile."

preparationsAt :: FilePath -> Planning [Review]
preparationsAt root = do
    names <- G.preparationNames root
    forM names $ \name -> G.storedPreparation root name >>= \case
        Just (inputs,saved) -> pure (Review saved.store saved.selected inputs)
        Nothing -> throwE ("Restore the inputs link for prepared generation " <> T.pack name <> " before moving the provider.")

profileAt :: FilePath -> Planning [(Integer,FilePath)]
profileAt root = map (\g -> (g.number,g.store)) <$> G.retained root

-- Hold even paths needed only by a waiting request or an earlier review.
rootPath :: FilePath -> FilePath -> Planning ()
rootPath link store = do
    exists <- lift (pathIsLink link)
    when exists $ do
        actual <- io "Read the generation link" (Dir.getSymbolicLinkTarget link)
        unless (actual == store) $
            throwE ("Check " <> T.pack link <> ". Expected " <> T.pack store <> " but found " <> T.pack actual <> ".")
    -- A link copied from another installation need not be registered here.
    G.protect link store

-- Keep otherwise unrooted requests independently of any one move. The
-- numbered profile and prepared sources already have their own roots.
protectAll :: FilePath -> Manifest -> Planning ()
protectAll root m = do
    let existing = map snd m.numbered <> map (.store) m.preparations
        directory store
            | store `elem` m.required && store `notElem` existing = root </> "handoff"
            | otherwise = root </> "handoff-temporary"
    forM_ (paths m) $ \store -> do
        let dir = directory store
        io "Create the handoff roots" (Dir.createDirectoryIfMissing True dir)
        unless (isAbsolute store && "-hostenv-provider" `T.isSuffixOf` T.pack store) $
            throwE ("Check the provider generation path in the move record. Found " <> T.pack store <> ".")
        rootPath (dir </> takeFileName store) store

-- The checkout lock permits only one move at a time. Remove links only,
-- leaving any independent request roots and the generation stores intact.
releaseTemporary :: FilePath -> IO ()
releaseTemporary root = do
    let dir = root </> "handoff-temporary"
    exists <- Dir.doesDirectoryExist dir
    when exists $ do
        names <- Dir.listDirectory dir
        forM_ names $ \name -> do
            let link = dir </> name
            symbolic <- pathIsLink link
            when symbolic (Dir.removeFile link)

checkPaths :: Manifest -> Planning ()
checkPaths m = forM_ (paths m) $ \store ->
    withExceptT (("Check generation " <> T.pack store <> " before continuing the move. ") <>) $ do
        G.verifyGeneration store
        plan <- G.storedPlan store
        reference <- G.entryPoint store
        result <- nix "." ["eval","--no-update-lock-file","--no-write-lock-file","--json",
            T.unpack reference <> "#deploy.nodes","--apply",
            "nodes: builtins.deepSeq (builtins.mapAttrs (_: node: builtins.mapAttrs (_: profile: profile.path.drvPath) node.profiles) nodes) (builtins.attrNames nodes)"]
        servers <- either (throwE . T.pack) pure (A.eitherDecodeStrict' (TE.encodeUtf8 result))
        unless (sort servers == sort (map K.toText (KM.keys plan.machines))) $
            throwE "The saved deployment and generated/plan.json list different servers. Restore the matching source and locks."

capture :: G.Context -> [FilePath] -> FilePath -> Planning Manifest
capture ctx required store = do
    let root = ctx.root
    numbered <- profileAt root
    selected <- selection root
    preparations <- preparationsAt root
    starting <- G.fileHashes ctx.checkout ctx.original
    G.unchanged ctx
    let m = Manifest numbered selected preparations required store starting
    checkPaths m
    checkSource root m
    protectAll root m
    pure m

checkSource :: FilePath -> Manifest -> Planning ()
checkSource root m = do
    number <- selection root
    previous <- G.readInputs (takeDirectory root) >>= G.ledger root (number >>= (`lookup` m.numbered))
    proposed <- readBytes (m.proposed </> G.state) >>= G.readState
    either throwE pure (Reservations.requireRetained previous proposed)
    numbered <- profileAt root
    preparations <- preparationsAt root
    unless ((numbered,number,preparations) == (m.numbered,m.selected,m.preparations)) $
        throwE "The source profile or prepared generations changed. Review the selected generation and prepare the move again."

copy :: Text -> [Text] -> Manifest -> Planning ()
copy address options m = do
    unless (all (not . T.any (`elem` (" \t\r\n" :: String))) (address:options)) $
        throwE "Use separate deployment SSH arguments without spaces for the Nix copy."
    void (run "." "env" (["NIX_SSHOPTS=" <> T.unpack (T.unwords options),
        "nix","--extra-experimental-features","nix-command flakes","copy","--to","ssh://" <> T.unpack address] <> paths m <> map (.inputs) m.preparations))

restore :: FilePath -> Text -> Manifest -> Planning ()
restore root revision m = do
    protectAll root m
    checkPaths m
    forM_ m.numbered $ \(number,store) -> do
        when (number <= 0) (throwE "Check the generation numbers in the provider move record.")
        rootPath (G.profile root <> "-" <> show number <> "-link") store
    forM_ m.preparations $ \review -> do
        saved <- G.readStoredInputs review.store review.inputs
        unless ((saved.store,saved.selected) == (review.store,review.selected)) $
            throwE ("The copied inputs at " <> T.pack review.inputs <> " differ from the reviewed generation. Check the source and repeat the copy.")
        G.linkPreparation rootPath root review.store review.inputs
    forM_ m.selected $ \number -> do
        when (lookup number m.numbered == Nothing) (throwE "The selected generation is missing from the move record.")
        void (run "." "nix-env" ["--profile",G.profile root,"--switch-generation",show number])
    verify root revision m

verify :: FilePath -> Text -> Manifest -> Planning ()
verify root revision m = do
    checkPaths m
    let checkout = takeDirectory root
    inputs <- G.readInputs checkout
    hashes <- G.fileHashes checkout inputs
    unless (hashes == m.starting) $
        throwE "The destination state.json, plan or locks differ from the reviewed revision. Restore the publishing checkout."
    stored <- G.providerRevision (Just m.proposed)
    planned <- G.storedPlan m.proposed
    actual <- G.storedPlan checkout
    unless (stored == Just revision && planned == actual) $
        throwE ("Check the plan and source revision for " <> T.pack m.proposed <> ". Expected commit " <> revision <> ".")
    checkSource root m

-- nix-env first creates a numbered link, then switches the selection.
-- Only a recorded receipt permits either change to the copied profile.
data Selection = Publish | SwitchTo Integer | Selected

verifySelection :: FilePath -> Text -> Manifest -> Bool -> Planning Selection
verifySelection root revision m received = do
    numbered <- profileAt root
    selected <- selection root
    let next = 1 + maximum (0 : map fst m.numbered)
        switched = selected == Just next
    if received && numbered == (next,m.proposed) : m.numbered && (selected == m.selected || switched) then do
        saved <- preparationsAt root
        let remaining = filter (\p -> p.store /= m.proposed) m.preparations
        verify root revision m{selected = selected, numbered = numbered,
            preparations = if switched && saved == remaining then remaining else m.preparations}
        pure (if switched then Selected else SwitchTo next)
    else verify root revision m >> pure Publish

select :: FilePath -> Manifest -> Selection -> Planning ()
select root m action = do
    case action of
        Publish -> do
            previous <- G.current root
            G.selectGeneration root previous m.proposed
        SwitchTo number -> do
            void (run "." "nix-env" ["--profile",G.profile root,"--switch-generation",show number])
            actual <- selection root
            unless (actual == Just number) $
                throwE "The destination did not select the reviewed generation. Check provider-plan and retry the transfer."
        Selected -> pure ()
    G.releasePreparation root m.proposed
    io "Release the temporary generation roots after selecting the move" (releaseTemporary root)
