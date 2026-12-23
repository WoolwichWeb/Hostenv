module Deployment where

import Cache qualified
import Data.List (nub)
import Data.Text (Text)
import Data.Text qualified as T
import Hostenv.Provider.Protocol.V1 qualified as V
import Miso (View,text)
import Miso.Html
import Miso.Html.Property (class_, disabled_, role_, selected_, value_)
import Miso.String (ms)
import Model

snapshot :: Model -> Maybe V.Snapshot
snapshot m = (.view) <$> m.entry.copy

openReview :: Cache.Review -> Model -> Model
openReview review m = m{preview=Just review,choice=label review.target,generation=review.generation,
    changed=maybe False (revisionChanged review) (snapshot m)}
  where
    label V.Fleet = "All servers"
    label target = destination target

revisionChanged :: Cache.Review -> V.Snapshot -> Bool
revisionChanged review v = not (T.null v.revision) && v.revision /= review.revision

-- A preparation may finish just before the corresponding inventory arrives.
-- Never substitute the working configuration or a different target in between.
available :: V.Snapshot -> Cache.Review -> Bool
available v review =
    let name = review.generation
        inventory = if v.selected == Just name then Just (V.Inventory v.nodes v.profiles)
                    else lookup name v.inventories
    in (review.publisher /= "service" || T.takeWhile (/=' ') v.publisher == "service") &&
       v.revision == review.revision && (v.selected == Just name || name `elem` v.prepared) &&
       case inventory of
          Nothing -> False
          Just (V.Inventory nodes profiles) -> case review.target of
              V.Fleet -> True
              V.Server node -> node `elem` nodes
              V.Environment profile node -> any (\(p,n) -> p == profile && maybe True (==n) node) profiles

blocked :: Model -> V.Task -> Bool
blocked m task | Just review <- m.preview = m.changed ||
    task /= V.Deploy (Just review.generation) review.target ||
    not (maybe False (\v -> available v review) (snapshot m))
blocked m (V.Deploy Nothing _) = m.changed || needsChoice m
blocked _ _ = False

-- A fresh tab has the account's saved reviews but no choice of its own.
-- Do not offer a fleet deployment as the default way to carry on.
needsChoice :: Model -> Bool
needsChoice m = not (null m.entry.reviews) && T.null m.choice && T.null m.generation

describe :: V.Task -> Text
describe V.Prepare = "Prepare a generation"
describe (V.PrepareReview target) = "Prepare a generation for " <> destination target
describe (V.Preview target) = "Preview changes for " <> destination target
describe (V.Deploy generation target) =
  "Deploy " <> maybe "the working configuration" ("generation " <>) generation <> " to " <> destination target
describe (V.Update preview projects) =
  (if preview then "Preview project updates for " else "Update without deploying to ") <>
  (if null projects then "all projects" else T.intercalate ", " projects)

destination :: V.Target -> Text
destination V.Fleet = "all servers"
destination (V.Server name) = name
destination (V.Environment profile node) = profile <> maybe "" (" on " <>) node

render :: Model -> View () () Model Action
render m = main_ [] $
    [header_ [] [strong_ [] [text "HOSTENV"], span_ [role_ "status"] [text (ms m.notice)]]] <>
    case snapshot m of
        Nothing -> []
        Just v ->
            let V.Inventory nodes profiles = case saved >>= flip lookup v.inventories of
                    Just plan -> plan
                    Nothing -> V.Inventory v.nodes v.profiles
                targets = ("All servers", V.Fleet) :
                    [(node,V.Server node) | node <- nodes] <>
                    [(profile <> " on " <> node,V.Environment profile (Just node)) | (profile,node) <- profiles]
                chosen = if T.null m.choice && not (needsChoice m) then "All servers" else m.choice
                selected = lookup chosen targets
                generations = nub (v.prepared <> maybe [] pure v.selected <> [r.generation | Just r <- [m.preview]])
                locked = m.preview /= Nothing || preparing m
                saved = if T.null m.generation then Nothing else Just m.generation
                action task label = button_ (onClick (Submit v.revision task):[disabled_ | not (online m) || not m.storageReady || m.tracking /= Nothing || T.null v.revision || blocked m task]) [text label]
                card heading content = section_ [] [h2_ [] [text heading],
                    if null content then p_ [] [text "No records yet."] else ul_ [] [li_ [] [text (ms t)] | t <- content]]
                -- The prepared generation can arrive in the same render as
                -- its option. Select it when the option itself is inserted.
                option current item = option_ [value_ (ms item),selected_ (current == item)] [text (ms item)]
                cancel r = button_ [onClick (CancelReview r)] [text "Cancel review"]
                reviewDetails r = p_ [] [text (ms ("Generation " <> r.generation <> " for " <> destination r.target <> " at " <> r.revision))]
                guidance r
                  | T.null v.revision = "Hostenv could not check the provider revision. Wait for the check to succeed before deploying."
                  | available v r = "Deploy uses this saved generation. Later edits to the working configuration are excluded."
                  | otherwise = "If the reviewed generation or target is no longer available, cancel this review and preview the changes again."
                reviews = case m.preview of
                  Just r -> [reviewDetails r,
                    p_ [] [text (guidance r)],
                    button_ (onClick ShowPreview:[disabled_ | not (online m) || not m.storageReady || m.tracking /= Nothing]) [text "Show preview output"],
                    cancel r]
                  Nothing -> [p_ [] [text "Resume a review or choose a target for a new deployment."] | needsChoice m] <>
                    [div_ [] [reviewDetails r,button_ (onClick (ResumeReview r):[disabled_ | m.tracking /= Nothing])
                                  [text "Resume review"],cancel r] | r <- m.entry.reviews]
            in [ h1_ [] [text "Projects"]
               , p_ [] [text (ms (v.publisher <> "  ·  " <> if T.null v.revision then "Branch unavailable" else v.revision))]
               , div_ [] [p_ [] [text (ms ("Managed checkout  " <> revision))] | Just revision <- [v.checkoutRevision], revision /= v.revision]
               , div_ [class_ "columns"] [card "Environments" v.projects,card "Servers" v.servers]
               ] <> (if hosted m.config && m.location.path /= m.config.base <> "/generation" then [] else
               [ section_ []
                    [ h2_ [] [text "Deployment"]
                    , p_ [] [text (ms ("Selected generation  " <> maybe "None" id v.selected))]
                    , div_ [] reviews
                    , label_ [] [text "Deploy to ",select_ ([onChange ChooseTarget,value_ (ms chosen)] <> [disabled_ | locked])
                        ([option_ [value_ (ms m.choice), disabled_,selected_ True] [text (if locked then ms m.choice else "Choose a target")] | selected == Nothing] <> map (option chosen . fst) targets)]
                    , label_ [] [text "Generation ",select_ ([onChange ChooseGeneration,value_ (ms m.generation)] <> [disabled_ | locked])
                        (option_ [value_ "",selected_ (T.null m.generation)] [text "Working configuration"] : map (option m.generation) generations)]
                    , if m.changed then p_ [role_ "alert"] [text "Check the provider revision and target. Preview the changes again before deploying."] else text ""
                    , case selected of
                        Just target | all (`elem` generations) saved -> div_ [] $
                            [p_ [] [text "Select Preview changes to save a generation and check the target before deploying."] | saved == Nothing] <>
                            [action (V.PrepareReview target) "Preview changes" | saved == Nothing] <>
                            [action V.Prepare "Prepare generation" | saved == Nothing] <>
                            [action (V.Deploy saved target) "Deploy"]
                        _ | needsChoice m -> text ""
                          | otherwise -> p_ [] [text "The plan has changed. Choose a current generation and target."]
                    ]
               , section_ []
                    [ h2_ [] [text "Update projects"]
                    , action (V.Update True []) "Preview project updates"
                    , action (V.Update False []) "Update all projects without deploying" ]
               , section_ []
                    [ h2_ [] [text "Request progress"]
                    , case m.tracking of
                        Just Tracking{missing=True,proposed=Just (V.Submit revision task)} -> div_ []
                          [p_ [] [text (ms (describe task <> " at revision " <> revision <> "."))]
                          ,if T.null v.revision then p_ [] [text "Wait for Hostenv to check the provider revision before trying again."]
                           else if revision /= v.revision then p_ [] [text "The revision has changed. Review the current plan before starting a new request."]
                           else button_ (onClick RetrySubmission : [disabled_ | not (online m) || not m.storageReady]) [text "Submit the same request again"]]
                        _ -> text ""
                    , label_ [] [text "Request identifier ",
                        input_ ([value_ (ms m.requestId),onInput EnterRequest] <> [disabled_ | m.tracking /= Nothing])]
                    , button_ (onClick Follow:[disabled_ | T.null m.requestId || not (online m) || not m.storageReady || m.tracking /= Nothing]) [text "Follow request"]
                    , case m.tracking of
                        Just t | t.missing || t.proposed == Nothing -> button_ [onClick StopFollowing] [text "Stop following this request"]
                        _ -> text ""
                    , if null m.entry.requests then text "" else p_ [] [text (ms ("Outstanding requests " <> T.intercalate ", " m.entry.requests))]
                    , pre_ [] [text (ms (T.unlines (reverse m.messages)))] ]
               ]) <> [card "Deployments" v.deployments]
