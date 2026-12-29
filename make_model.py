# Builds the Burn model: a YOLO-sized stack of 3x3 convolutions with random weights.
# It predicts nothing useful; it only has the shape of work the Neural Engine runs at full power.
# Usage: make_model.py [side] [output]. The watch build uses side 64 (Models/BurnWatch.mlpackage).
import sys

import coremltools as ct
import numpy as np
from coremltools.converters.mil import Builder as mb

S = int(sys.argv[1]) if len(sys.argv) > 1 else 128
OUT = sys.argv[2] if len(sys.argv) > 2 else "Models/Burn.mlpackage"
C, LAYERS = 128, 12  # 2 * C*C*9 * S*S * LAYERS: 58 GFLOP at side 128, 14.5 at 64 (see ANELoad in Load.swift)
rng = np.random.default_rng(0)


@mb.program(input_specs=[mb.TensorSpec(shape=(1, C, S, S))], opset_version=ct.target.iOS17)
def burn(x):
    for _ in range(LAYERS):
        w = rng.normal(0, (2 / (9 * C)) ** 0.5, (C, C, 3, 3)).astype(np.float32)
        x = mb.relu(x=mb.conv(x=x, weight=w, pad_type="same"))
    return mb.reduce_mean(x=x, axes=[2, 3], keep_dims=False, name="y")


model = ct.convert(burn, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
                   compute_precision=ct.precision.FLOAT16)
model.save(OUT)
