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

main :: IO ()
main = do
  analysisResult <- checkParallel AnalysisTests.analysisGroup
  neoMusicResult <- checkParallel NeoMusicTests.neoMusicGroup
  scoreResult <- checkParallel NeoMusicScoreTests.scoreGroup
  cliResult <- checkParallel CliTests.cliGroup
  goldenResult <- checkParallel GoldenTests.goldenGroup
  checkResult <- checkParallel CheckTests.checkGroup
  samplesResult <- checkParallel SamplesTests.samplesGroup
  unless (analysisResult && neoMusicResult && scoreResult && cliResult && goldenResult && checkResult && samplesResult) exitFailure
