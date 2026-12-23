{-# LANGUAGE OverloadedStrings #-}

module Hostenv.UI.Layout (page, adminPage) where

import Data.Text (Text)
import Hostenv.Provider.Protocol.V1.Admin hiding (Action(..), Observation(..), ServerResult(..))
import Hostenv.Provider.Protocol.V1.Projects
import Hostenv.UI.State
import Hostenv.UI.Common
import Hostenv.UI.Elements
import Miso.Html.Element qualified as H
import Miso.Property (prop,key_)
import Miso.String (ms)


page :: Context -> Text -> Content m a -> Content m a
page _ title body = document mempty title (element H.div_ [class_ "narrow"] body)

adminPage :: Context -> Text -> Text -> Content m a -> Content m a
adminPage cfg active = document navigation
  where
    navigation = do
      element H.nav_ [makeAttribute "aria-label" "Main"] $ do
        item "/" "Projects"
        item "/deployments" "Deployments"
        item "/host-keys" "Servers"
        item "/repository-access" "Repository access"
      element H.a_ [class_ "sign-out", href_ (uiPath cfg "/logout")] "Sign out"
    item :: Text -> Content m a -> Content m a
    item route = element H.a_ ([href_ (uiPath cfg route)] <> [makeAttribute "aria-current" "page" | route == active])

document :: Content m a -> Text -> Content m a -> Content m a
document navigation title body = do
  windowTitle (title <> " · Hostenv")
  element H.a_ [class_ "skip", href_ "#content"] "Skip to content"
  element H.header_ [] $ element H.div_ [class_ "wrap top"] $ do
    element H.div_ [class_ "brand"] $ do
      brand
      "hostenv"
    navigation
  element H.main_ [class_ "wrap", id_ "content", tabindex_ "-1"] body
