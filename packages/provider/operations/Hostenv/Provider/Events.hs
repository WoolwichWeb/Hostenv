module Hostenv.Provider.Events
    (module Hostenv.Provider.Progress, Output(..), ProgressHandler, quiet) where

import Hostenv.Provider.Progress
import Data.Text (Text)

type ProgressHandler = ProgressEvent -> IO (Either Problem ())

data Output = Output
    { message :: Text -> IO ()
    , diagnostic :: Text -> IO ()
    , receive :: ProgressHandler
    }

quiet :: Output
quiet = Output (const (pure ())) (const (pure ())) (const (pure (Right ())))
