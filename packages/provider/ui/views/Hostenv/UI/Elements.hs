{-# LANGUAGE TypeFamilies, DerivingStrategies #-}
module Hostenv.UI.Elements where

import Control.Monad.Trans.Writer.Strict
import Data.Monoid (First(..))
import Data.String (IsString(..))
import Data.Text (Text)
import Data.Text qualified as T
import Miso (View,Attribute,text)
import Miso.Html.Element qualified as H
import Miso.Html.Property qualified as Attr
import Miso.Property (prop)
import Miso.String (ms)
import Miso.Svg.Element qualified as SVG

-- Collect sibling Miso views in order, including those produced by loops
-- and conditional sections. The outer layout supplies the window title.
type Views m a = [View () () m a]
newtype Elements m a v = Elements (Writer (First Text,Views m a) v)
  deriving newtype (Functor, Applicative, Monad)
type Content m a = Elements m a ()

instance (v ~ ()) => IsString (Elements m a v) where fromString = toHtml . T.pack
instance (v ~ ()) => Semigroup (Elements m a v) where (<>) = (>>)
instance (v ~ ()) => Monoid (Elements m a v) where mempty = pure ()

render :: Content m a -> (Maybe Text,Views m a)
render (Elements w) = let (First title,body) = execWriter w in (title,body)

windowTitle :: Text -> Content m a
windowTitle title = Elements (tell (First (Just title),[]))

emit :: View () () m a -> Content m a
emit view = Elements (tell (mempty,[view]))

element :: ([Attribute m a] -> Views m a -> View () () m a) -> [Attribute m a] -> Content m a -> Content m a
element tag attrs body = emit (tag attrs (snd (render body)))

toHtml :: Text -> Content m a
toHtml = emit . text . ms

input_ :: [Attribute m a] -> Content m a
input_ = emit . H.input_

makeAttribute :: Text -> Text -> Attribute m a
makeAttribute name = prop (ms name)
data_ :: Text -> Text -> Attribute m a
data_ name = makeAttribute ("data-" <> name)
action_, autocomplete_, class_, for_, href_, hidden_, id_, method_, name_, open_, placeholder_, role_, rows_, spellcheck_, tabindex_, type_, value_, disabled_ :: Text -> Attribute m a
action_ = makeAttribute "action"
autocomplete_ = makeAttribute "autocomplete"
class_ = Attr.class_ . ms
for_ = makeAttribute "for"
href_ = makeAttribute "href"
hidden_ _ = prop "hidden" True
id_ = makeAttribute "id"
method_ = makeAttribute "method"
name_ = makeAttribute "name"
open_ _ = prop "open" True
placeholder_ = makeAttribute "placeholder"
role_ = makeAttribute "role"
rows_ = makeAttribute "rows"
spellcheck_ value = prop "spellcheck" (value == "true")
tabindex_ = makeAttribute "tabindex"
type_ = makeAttribute "type"
value_ = makeAttribute "value"
disabled_ _ = prop "disabled" True

brand :: Content m a
brand = emit $ SVG.svg_ [prop "width" ("32"::Text),prop "height" ("32"::Text),prop "viewBox" ("0 0 32 32"::Text),prop "aria-hidden" ("true"::Text)]
      [SVG.rect_ [prop "width" ("32"::Text),prop "height" ("32"::Text),prop "fill" ("#005b62"::Text),prop "rx" ("8"::Text)]
      ,SVG.path_ [prop "d" ("M8 7v18m16-18v18M8 16h16"::Text),prop "fill" ("none"::Text),prop "stroke" ("#fff"::Text),prop "stroke-width" ("3.2"::Text)]]
