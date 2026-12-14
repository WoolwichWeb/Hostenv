module Hostenv.Provider.Reservations
    ( Reservations, decode, merge, accounts, fromPlan, toObject ) where

import Control.Monad (foldM, unless, when)
import Data.Aeson ((.:), (.:?), (.!=), (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (parseEither)
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as M
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T

data Reservation = Reservation Integer (S.Set Text) deriving Eq
newtype Reservations = Reservations (M.Map Text Reservation) deriving Eq

accounts :: Reservations -> M.Map Text Integer
accounts (Reservations rs) = M.map (\(Reservation uid _) -> uid) rs

toObject :: Reservations -> A.Object
toObject (Reservations rs) = KM.fromList
    [(K.fromText name, A.object ["userName" .= name, "uid" .= uid, "virtualHosts" .= hosts])
    | (name, Reservation uid hosts) <- M.toList rs]

decode :: BL.ByteString -> Either Text Reservations
decode raw = do
    entries <- either (Left . T.pack) Right $ A.eitherDecode' raw >>= parseEither
        (A.withObject "reservations" $ \o -> KM.traverseWithKey entry (KM.delete "_description" o))
    checked (M.fromList [(K.toText name, r) | (name, r) <- KM.toList entries])
  where
    entry name = A.withObject "reservation" $ \o -> do
        user <- o .:? "userName" .!= K.toText name
        uid <- o .: "uid"
        unless (user == K.toText name && not (T.null user) && uid > 0 && uid < 4294967295) $
            fail ("Check the account and UID reserved for " <> T.unpack user)
        Reservation uid <$> o .:? "virtualHosts" .!= S.empty

fromPlan :: M.Map Text Integer -> A.Object -> Either Text Reservations
fromPlan known plan = do
    envs <- either (Left . T.pack) Right $ parseEither (.: "environments") plan
    entries <- either (Left . T.pack) Right $ parseEither (KM.traverseWithKey entry) envs
    decode (A.encode entries)
  where
    entry name = A.withObject "environment" $ \env -> do
        host <- env .: "hostenv"
        user <- host .: "userName"
        unless (user == K.toText name) (fail "Environment name and account differ")
        proposed <- env .: "uid"
        let uid = M.findWithDefault proposed user known
        hosts <- env .:? "virtualHosts" .!= KM.empty
        pure $ A.object ["userName" .= user, "uid" .= (uid :: Integer), "virtualHosts" .= KM.keys (hosts :: A.Object)]

checked :: M.Map Text Reservation -> Either Text Reservations
checked rs = do
    let duplicates names = M.keys (M.filter (> (1 :: Int)) (M.fromListWith (+) [(n, 1) | n <- names]))
        conflicts = duplicates [T.pack (show uid) | Reservation uid _ <- M.elems rs]
            <> duplicates [T.toLower host | Reservation _ hosts <- M.elems rs, host <- S.toList hosts]
    unless (null conflicts) $ Left ("Several accounts claim the same UID or hostname. Review " <> T.intercalate ", " conflicts)
    pure (Reservations rs)

-- A checkout may have moved backwards while the installation retained
-- newer allocations. Neither side may release an existing reservation.
merge :: Reservations -> Reservations -> Either Text Reservations
merge (Reservations previous) (Reservations incoming) =
    foldM add previous (M.toList incoming) >>= checked
  where
    add rs (name, record@(Reservation uid hosts)) = case M.lookup name rs of
        Nothing -> Right (M.insert name record rs)
        Just (Reservation old reserved) -> do
            when (uid /= old) $ Left ("The UID for " <> name <> " changed from " <> T.pack (show old) <> " to " <> T.pack (show uid) <> ". Compare state.json with the last backup.")
            pure (M.insert name (Reservation uid (S.union hosts reserved)) rs)
