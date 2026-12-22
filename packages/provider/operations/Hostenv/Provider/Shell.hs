module Hostenv.Provider.Shell (shellEscape) where

import Data.Text (Text)
import Data.Text qualified as T

-- Quote one argument, including an empty one, for a POSIX shell.
shellEscape :: Text -> Text
shellEscape value = "'" <> T.replace "'" "'\\''" value <> "'"
