app [target] { star: platform "../../roc-fuzz/platform/main.roc" }

import star.Star
import FuzzSolver
import FuzzDimacs

target = Star.suite([FuzzSolver.suite, FuzzDimacs.suite])
