{-# LANGUAGE TemplateHaskell #-}
-- | First pronunciation per spelling from CMUdict 0.7a. Embed the pinned table
-- so checking a score works in a standalone binary without an installer.
module NeoMusic.Pronunciation (pronunciation) where

import qualified Data.ByteString.Char8 as B
import Data.Char (isAscii, isDigit, toLower)
import qualified Data.Map.Strict as M
import Language.Haskell.TH.Syntax (addDependentFile, lift, runIO)

dictionary :: M.Map B.ByteString B.ByteString
dictionary = M.fromDistinctAscList [B.break (== ' ') row | row <- B.lines bytes]
  where
    bytes = B.pack $(do
      let path = "assets/dictionary/english.dict"
      addDependentFile path
      runIO (readFile path) >>= lift)

-- Consonants between vowel nuclei go with the following syllable, matching
-- the runner's existing manual-chain convention. Last-syllable codas stay put.
pronunciation :: String -> Maybe [[String]]
pronunciation word = case lookup key fillers of
  Just phones -> Just [phones]
  Nothing | all isAscii key -> chunks . words . B.unpack <$> M.lookup (B.pack key) dictionary
          | otherwise -> Nothing
  where
    key = map toLower word
    fillers = [("mmm",["M"]),("mm",["M"]),("hmm",["HH","M"]),("ooh",["UW1"]),("ahh",["AA1"]),("oh",["OW1"])]
    vowel = any isDigit
    chunks phones = case break vowel phones of
      (onset,v:more) | any vowel more -> (onset ++ [v]) : chunks more
      _ -> [phones]
