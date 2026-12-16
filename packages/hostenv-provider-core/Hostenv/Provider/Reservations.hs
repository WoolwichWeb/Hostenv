module Hostenv.Provider.Reservations
    ( Reservations, decode, merge, requireRetained, accounts, retiredHostnames, validProfileName, checkPlanAccounts, fromEnvironments, useKnownUids, toObject ) where

import Control.Monad (foldM, forM_, unless, when)
import Data.Aeson ((.:), (.:?), (.!=), (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither, (<?>), JSONPathElement(Key))
import Data.Char (isAlphaNum)
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as M
import Data.Set qualified as S
import Data.Text (Text)
import Data.Text qualified as T

data Reservation = Reservation Integer (S.Set Text) deriving Eq
newtype Reservations = Reservations (M.Map Text Reservation) deriving Eq

accounts :: Reservations -> M.Map Text Integer
accounts (Reservations rs) = M.map (\(Reservation uid _) -> uid) rs

retiredHostnames :: S.Set Text -> Reservations -> S.Set Text
retiredHostnames active (Reservations rs) =
    S.unions [hosts | Reservation _ hosts <- M.elems (M.withoutKeys rs active)]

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
        hosts <- o .:? "virtualHosts" .!= S.empty
        reservation name user uid hosts

validProfileName :: Text -> Bool
validProfileName name = not (T.null name) && T.all (\c -> isAlphaNum c || c == '-' || c == '_') name

reservation :: K.Key -> Text -> Integer -> S.Set Text -> Parser Reservation
reservation name user uid hosts = do
    unless (user == K.toText name && validProfileName user && user /= "system") $
        fail ("Check the account and UID reserved for " <> K.toString name)
    pure (Reservation uid hosts)

-- A plan being imported describes existing accounts. Never allocate an
-- identity from its contents to fill a gap in the supplied reservations.
checkPlanAccounts :: Reservations -> KM.KeyMap A.Object -> Either Text ()
checkPlanAccounts known envs = do
    active <- fromEnvironments envs
    let reserved = accounts known
    forM_ (M.toList (accounts active)) $ \(user, uid) ->
        unless (M.lookup user reserved == Just uid) $
            Left ("There is no matching reservation for " <> user <> " with UID " <> T.pack (show uid) <> ".")

fromEnvironments :: KM.KeyMap A.Object -> Either Text Reservations
fromEnvironments envs = do
    entries <- either (Left . T.pack) Right $ parseEither (KM.traverseWithKey entry) envs
    checked (M.fromList [(K.toText name, r) | (name, r) <- KM.toList entries])
  where
    entry name env = parseAccount name env <?> Key name
    parseAccount name env = do
        host <- env .: "hostenv"
        user <- host .: "userName"
        uid <- env .: "uid"
        hosts <- env .:? "virtualHosts" .!= KM.empty
        reservation name user uid (S.fromList (map K.toText (KM.keys (hosts :: A.Object))))

-- Only a fresh evaluation has provisional UIDs. Never renumber a saved plan.
useKnownUids :: M.Map Text Integer -> Reservations -> Either Text Reservations
useKnownUids known (Reservations rs) = checked (M.mapWithKey assign rs)
  where
    assign user (Reservation uid hosts) = Reservation (M.findWithDefault uid user known) hosts

checked :: M.Map Text Reservation -> Either Text Reservations
checked rs = do
    forM_ (M.toList rs) $ \(user, Reservation uid _) ->
        unless (uid > 0 && uid < 4294967295) $
            Left ("Check the UID reserved for " <> user <> ".")
    let claims kind entries =
            [kind <> value <> " claimed by " <> T.intercalate " and " (S.toList owners)
            | (value, owners) <- M.toList (M.fromListWith S.union entries), S.size owners > 1]
        conflicts = claims "UID " [(T.pack (show uid), S.singleton name) | (name, Reservation uid _) <- M.toList rs]
            <> claims "hostname " [(T.toLower host, S.singleton name) | (name, Reservation _ hosts) <- M.toList rs, host <- S.toList hosts]
    unless (null conflicts) $ Left ("Compare state.json with your backups. Resolve " <> T.intercalate ", " conflicts <> ".")
    pure (Reservations rs)

-- Historical snapshots can show that the checkout has lost an allocation.
-- Only explicit recovery can put it back.
requireRetained :: Reservations -> Reservations -> Either Text ()
requireRetained (Reservations previous) (Reservations current) =
    forM_ (M.toList previous) $ \(name, Reservation uid hosts) -> do
        let missing item = Left ("state.json has lost " <> item <> " reserved for " <> name <>
                ". Compare the saved generation with Git and backups, then run hostenv-provider recover before planning.")
        case M.lookup name current of
            Just (Reservation actual retained) | actual == uid ->
                forM_ (S.toList (hosts S.\\ retained)) (missing . ("hostname " <>))
            _ -> missing ("UID " <> T.pack (show uid))

merge :: Reservations -> Reservations -> Either Text Reservations
merge (Reservations previous) (Reservations incoming) =
    foldM add previous (M.toList incoming) >>= checked
  where
    add rs (name, record@(Reservation uid hosts)) = case M.lookup name rs of
        Nothing -> Right (M.insert name record rs)
        Just (Reservation old reserved) -> do
            when (uid /= old) $ Left ("The UID for " <> name <> " changed from " <> T.pack (show old) <> " to " <> T.pack (show uid) <> ". Compare state.json with the last backup.")
            pure (M.insert name (Reservation uid (S.union hosts reserved)) rs)
