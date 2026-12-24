module Main (main) where

import Control.Monad (unless)
import Hedgehog (checkParallel)
import System.Exit (exitFailure)
import qualified AnalysisTests
import qualified CheckTests
import qualified CliTests
import qualified GoldenTests
import qualified NeoMusicScoreTests
import qualified NeoMusicTests
import qualified SamplesTests
import qualified SingerTests
import qualified VoiceTests

main :: IO ()
main = do
  analysisResult <- checkParallel AnalysisTests.analysisGroup
  neoMusicResult <- checkParallel NeoMusicTests.neoMusicGroup
  scoreResult <- checkParallel NeoMusicScoreTests.scoreGroup
  cliResult <- checkParallel CliTests.cliGroup
  goldenResult <- checkParallel GoldenTests.goldenGroup
  checkResult <- checkParallel CheckTests.checkGroup
  samplesResult <- checkParallel SamplesTests.samplesGroup
  singerResult <- checkParallel SingerTests.singerGroup
  voiceResult <- checkParallel VoiceTests.voiceGroup
  unless (analysisResult && neoMusicResult && scoreResult && cliResult && goldenResult && checkResult && samplesResult && singerResult && voiceResult) exitFailure
