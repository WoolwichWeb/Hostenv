{-# LANGUAGE OverloadedStrings, OverloadedRecordDot, DeriveGeneric, DeriveAnyClass #-}
-- Only the anonymous shell and the files named by a release are cacheable.
module Hostenv.Provider.Shell (serve, session, failure) where

import Data.Maybe (isJust)
import qualified Data.Aeson as A
import Data.Aeson ((.=))
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Char (isHexDigit)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import GHC.Generics (Generic)
import Hostenv.Provider.Client (digest)
import Network.HTTP.Types
import Network.Wai
import System.Environment (getEnv)
import System.FilePath ((</>),takeExtension)

data Release = Release
  { protocol :: Int, wasm :: Text, script :: Text, style :: Text, small :: Text, large :: Text }
  deriving (Generic,A.FromJSON,A.ToJSON)

session :: Status -> A.Value -> Response
session code body = responseLBS code [(hCacheControl,"no-store"),(hContentType,"application/json")] (A.encode body)

serve :: Bool -> Text -> [Text] -> Application
serve hosted path route = respondWith hosted path route Nothing

failure :: Text -> Status -> Text -> Application
failure path status reason = respondWith True path [] (Just (status,reason))

respondWith :: Bool -> Text -> [Text] -> Maybe (Status,Text) -> Application
respondWith hosted path route problem req respond = do
  dir <- getEnv "HOSTENV_UI"
  files <- BL.readFile (dir </> "release.json")
  worker <- BL.readFile (dir </> "sw.js")
  template <- BL.readFile (dir </> "index.html")
  let base = if path == "/" then "" else path
      scope = if T.null base then "/" else base
      file name = base <> "/app/" <> name
      release = digest (BL.toStrict (files <> worker <> template))
      icon name size = A.object ["src" .= file name,"sizes" .= (size :: Text),"type" .= ("image/png" :: Text)]
      headers mime = [(hContentType,mime),(hCacheControl,"no-cache"),("X-Content-Type-Options","nosniff")]
      respondFile :: Release -> Text -> IO ResponseReceived
      respondFile r name = do
        let filename = T.unpack name
            mime = case takeExtension filename of
              ".wasm" -> "application/wasm"
              ".css" -> "text/css"
              ".js" -> "text/javascript"
              _ -> "image/png"
            compressed = any ("gzip" `BS.isInfixOf`) (lookup "Accept-Encoding" (requestHeaders req))
            suffix = if compressed then ".gz" else ""
            immutable = [(hCacheControl,"public, max-age=31536000, immutable"),(hContentType,mime),("Vary","Accept-Encoding")]
              <> [("Content-Encoding","gzip") | compressed]
        if name `elem` [r.wasm,r.script,r.style,r.small,r.large] && T.length name >= 67 &&
           T.all isHexDigit (T.take 64 name) && T.drop 64 name `elem` [".js",".css",".wasm",".png"]
          then respond (responseFile status200 immutable (dir </> (filename <> suffix)) Nothing)
          else respond (responseLBS status404 [] "Unknown release file.")
  case A.eitherDecode files of
    Left _ -> respond (responseLBS status503 [] "Check release.json in the configured Hostenv UI package.")
    Right r -> case route of
      ["app",name] -> respondFile r name
      ["sw.js"] | hosted -> respond $ responseLBS status200
        (("Service-Worker-Allowed",TE.encodeUtf8 scope):headers "text/javascript") $
        "const release = " <> A.encode (A.object ["version" .= release,"base" .= base,"files" .= r]) <> ";\n" <> worker
      ["manifest.webmanifest"] | hosted -> respond $ responseLBS status200 (headers "application/manifest+json") $
        A.encode (A.object ["name" .= ("Hostenv" :: Text),"short_name" .= ("Hostenv" :: Text),
          "scope" .= scope,"start_url" .= scope,"id" .= scope,"display" .= ("standalone" :: Text),
          "theme_color" .= ("#005b62" :: Text),"background_color" .= ("#f6f8f8" :: Text),
          "icons" .= [icon r.small "192x192",icon r.large "512x512"]])
      _ -> do
        let html = T.replace "@base@" (escape base)
                 . T.replace "@release@" release
                 . T.replace "@protocol@" (T.pack (show r.protocol))
                 . T.replace "@wasm@" (escape (file r.wasm))
                 . T.replace "@style@" (escape (file r.style))
                 . T.replace "@script@" (escape (file r.script))
                 . T.replace "@manifest@" (if hosted then "manifest" else "alternate")
                 $ TE.decodeUtf8 (BL.toStrict template)
            body = T.replace "@error@" (maybe "" (escape . snd) problem) html
            caching = if isJust problem then [(hCacheControl,"no-store")] else [(hCacheControl,"no-cache")]
        respond $ responseLBS (maybe status200 fst problem)
          ([(hContentType,"text/html; charset=utf-8"),("X-Frame-Options","DENY"),("Referrer-Policy","no-referrer")] <> caching)
          (BL.fromStrict (TE.encodeUtf8 body))
  where
    escape = T.replace "\"" "&quot;" . T.replace ">" "&gt;" . T.replace "<" "&lt;" . T.replace "&" "&amp;"
