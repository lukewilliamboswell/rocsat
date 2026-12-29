app [target] { star: platform "https://github.com/lukewilliamboswell/roc-star/releases/download/0.12.0/7EmMX5DqWBktmkDiNwF9BQquac3AjPPZ66uM6nNNv1v9.tar.zst" }

import star.Star
import FuzzSolver
import FuzzDimacs

target = Star.suite([FuzzSolver.suite, FuzzDimacs.suite])
