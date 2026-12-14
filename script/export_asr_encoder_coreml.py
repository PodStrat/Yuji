#!/usr/bin/env python3
"""Export the 24-layer Transformer + output projections of Qwen3-ASR AudioEncoder
to a CoreML Apple Neural Engine (.mlmodelc) bundle and verify numerical parity.

Usage:
  ./script/export_asr_encoder_coreml.py [speech_model_dir]
"""
import argparse
import glob
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def find_default_asr_dir() -> Path | None:
    root = Path.home() / "Library/Application Support/Yuji/Models"
    if not root.exists():
        return None
    for cfg_path in sorted(root.glob("*/config.json")):
        try:
            cfg = json.loads(cfg_path.read_text())
        except Exception:
            continue
        if cfg.get("model_type") == "qwen3_asr":
            ac = cfg.get("thinker_config", {}).get("audio_config", {})
            if ac.get("n_window") == 50 and ac.get("n_window_infer") == 800:
                return cfg_path.parent
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model_dir", nargs="?", help="Qwen3-ASR model directory")
    parser.add_argument("--quiet", action="store_true")
    args = parser.parse_args()

    model_dir = Path(args.model_dir) if args.model_dir else find_default_asr_dir()
    if model_dir is None or not (model_dir / "config.json").exists():
        print("Could not find Qwen3-ASR model directory", file=sys.stderr)
        return 1

    import coremltools as ct
    import numpy as np
    from safetensors import safe_open
    import torch
    import torch.nn as nn
    import torch.nn.functional as F

    cfg = json.loads((model_dir / "config.json").read_text())
    ac = cfg.get("thinker_config", cfg).get("audio_config", cfg)
    d_model = int(ac.get("d_model", 1024))
    num_heads = int(ac.get("encoder_attention_heads", 16))
    ffn_dim = int(ac.get("encoder_ffn_dim", 4096))
    num_layers = int(ac.get("encoder_layers", 24))
    output_dim = int(ac.get("output_dim", 2048))
    n_window = int(ac.get("n_window", 50))
    n_window_infer = int(ac.get("n_window_infer", 800))
    if n_window != 50 or n_window_infer != 800:
        print(f"Unsupported window geometry: n_window={n_window}, n_window_infer={n_window_infer}", file=sys.stderr)
        return 1

    # Feature length per 100-frame conv chunk after 3 stride-2 conv layers = 13; 8 chunks/window = 104
    max_window_len = (n_window_infer // (n_window * 2)) * 13
    head_dim = d_model // num_heads

    class Qwen3ASRAttention(nn.Module):
        def __init__(self):
            super().__init__()
            self.q_proj = nn.Linear(d_model, d_model, bias=True)
            self.k_proj = nn.Linear(d_model, d_model, bias=True)
            self.v_proj = nn.Linear(d_model, d_model, bias=True)
            self.out_proj = nn.Linear(d_model, d_model, bias=True)

        def forward(self, x: torch.Tensor, attn_mask: torch.Tensor) -> torch.Tensor:
            B, L, _ = x.shape
            q = self.q_proj(x).view(B, L, num_heads, head_dim).transpose(1, 2)
            k = self.k_proj(x).view(B, L, num_heads, head_dim).transpose(1, 2)
            v = self.v_proj(x).view(B, L, num_heads, head_dim).transpose(1, 2)
            # Explicit matmul avoids coremltools MIL SDPA 4D mask broadcast bugs.
            scores = torch.matmul(q, k.transpose(-2, -1)) * (head_dim ** -0.5) + attn_mask
            probs = torch.softmax(scores, dim=-1)
            attn = torch.matmul(probs, v)
            return self.out_proj(attn.transpose(1, 2).reshape(B, L, d_model))

    class Qwen3ASREncoderLayer(nn.Module):
        def __init__(self):
            super().__init__()
            self.self_attn = Qwen3ASRAttention()
            self.self_attn_layer_norm = nn.LayerNorm(d_model, eps=1e-5)
            self.fc1 = nn.Linear(d_model, ffn_dim, bias=True)
            self.fc2 = nn.Linear(ffn_dim, d_model, bias=True)
            self.final_layer_norm = nn.LayerNorm(d_model, eps=1e-5)

        def forward(self, x: torch.Tensor, attn_mask: torch.Tensor) -> torch.Tensor:
            r = x
            x = self.self_attn_layer_norm(x)
            x = r + self.self_attn(x, attn_mask)
            r = x
            x = self.final_layer_norm(x)
            x = r + self.fc2(F.gelu(self.fc1(x), approximate="none"))
            return x

    class Qwen3ASREncoderTransformer(nn.Module):
        def __init__(self):
            super().__init__()
            self.layers = nn.ModuleList([Qwen3ASREncoderLayer() for _ in range(num_layers)])
            self.ln_post = nn.LayerNorm(d_model, eps=1e-5)
            self.proj1 = nn.Linear(d_model, d_model, bias=True)
            self.proj2 = nn.Linear(d_model, output_dim, bias=True)

        def forward(self, hidden_states: torch.Tensor, attn_mask: torch.Tensor) -> torch.Tensor:
            x = hidden_states
            for layer in self.layers:
                x = layer(x, attn_mask)
            x = self.ln_post(x)
            x = F.gelu(self.proj1(x), approximate="none")
            return self.proj2(x)

    weights: dict[str, torch.Tensor] = {}
    for sf in sorted(glob.glob(str(model_dir / "*.safetensors"))):
        with safe_open(sf, framework="pt") as f:
            for k in f.keys():
                norm_k = k[len("thinker."):] if k.startswith("thinker.") else k
                if norm_k.startswith("audio_tower.layers.") or norm_k.startswith(("audio_tower.ln_post.", "audio_tower.proj1.", "audio_tower.proj2.")):
                    sub_k = norm_k[len("audio_tower."):]
                    weights[sub_k] = f.get_tensor(k).to(torch.float32)

    module = Qwen3ASREncoderTransformer().eval()
    missing, unexpected = module.load_state_dict(weights, strict=True)
    if missing or unexpected:
        print(f"State dict mismatch: missing={missing}, unexpected={unexpected}", file=sys.stderr)
        return 1

    with torch.no_grad():
        ex_x = torch.randn(1, max_window_len, d_model, dtype=torch.float32)
        ex_mask = torch.zeros(1, 1, 1, max_window_len, dtype=torch.float32)
        traced = torch.jit.trace(module, (ex_x, ex_mask))

        mlmodel = ct.convert(
            traced,
            inputs=[
                ct.TensorType(name="hidden_states", shape=(1, max_window_len, d_model), dtype=np.float16),
                ct.TensorType(name="attn_mask", shape=(1, 1, 1, max_window_len), dtype=np.float16),
            ],
            outputs=[ct.TensorType(name="audio_features", dtype=np.float16)],
            compute_precision=ct.transform.FP16ComputePrecision(
                op_selector=lambda op: op.op_type not in ("layer_norm", "softmax")
            ),
            minimum_deployment_target=ct.target.macOS15,
        )

        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            pkg_path = td_path / "audio_encoder_ane.mlpackage"
            mlmodel.save(str(pkg_path))

            ane_model = ct.models.MLModel(str(pkg_path), compute_units=ct.ComputeUnit.ALL)

            # Numerical parity checks on full (104) and partial (37) windows
            rng = np.random.default_rng(42)
            for valid_len in [max_window_len, 37]:
                x_np = np.zeros((1, max_window_len, d_model), dtype=np.float32)
                x_np[0, :valid_len, :] = rng.standard_normal((valid_len, d_model)).astype(np.float32) * 0.5
                m_np = np.zeros((1, 1, 1, max_window_len), dtype=np.float32)
                if valid_len < max_window_len:
                    m_np[0, 0, 0, valid_len:] = -1e4

                # Compare masked window vs unpadded PyTorch reference of exact valid_len!
                ref_unpadded = module(
                    torch.from_numpy(x_np[:, :valid_len, :]),
                    torch.zeros(1, 1, 1, valid_len, dtype=torch.float32),
                ).numpy()[0]
                ane_out = ane_model.predict({
                    "hidden_states": x_np.astype(np.float16),
                    "attn_mask": m_np.astype(np.float16),
                })["audio_features"].astype(np.float32)[0, :valid_len, :]

                max_diff = float(np.max(np.abs(ref_unpadded - ane_out)))
                mean_diff = float(np.mean(np.abs(ref_unpadded - ane_out)))
                if not args.quiet:
                    print(f"Parity check (valid_len={valid_len}): max_abs={max_diff:.5f}, mean_abs={mean_diff:.6f}")
                if max_diff > 0.005 or mean_diff > 0.0005:
                    print(f"Numerical parity check FAILED for valid_len={valid_len}!", file=sys.stderr)
                    return 1

            # Warm & benchmark
            inp = {"hidden_states": x_np.astype(np.float16), "attn_mask": np.zeros((1, 1, 1, max_window_len), dtype=np.float16)}
            for _ in range(3):
                _ = ane_model.predict(inp)
            times = []
            for _ in range(10):
                t0 = time.perf_counter()
                _ = ane_model.predict(inp)
                times.append((time.perf_counter() - t0) * 1000)
            times.sort()
            if not args.quiet:
                print(f"CoreML ALL mixed-precision real weights P50={times[len(times)//2]:.2f}ms min={times[0]:.2f}ms")

            compiled_parent = td_path / "compiled"
            compiled_parent.mkdir()
            subprocess.check_call(
                ["xcrun", "coremlcompiler", "compile", str(pkg_path), str(compiled_parent)],
                stdout=subprocess.DEVNULL if args.quiet else None,
            )
            built = compiled_parent / "audio_encoder_ane.mlmodelc"
            if not built.exists():
                print("coremlcompiler did not produce audio_encoder_ane.mlmodelc", file=sys.stderr)
                return 1

            dest = model_dir / "audio_encoder_ane.mlmodelc"
            staging = model_dir / f".audio_encoder_ane.mlmodelc.tmp.{os.getpid()}"
            if staging.exists():
                shutil.rmtree(staging)
            shutil.copytree(built, staging)
            if dest.exists():
                shutil.rmtree(dest)
            os.replace(staging, dest)
            print(f"Installed CoreML ANE encoder: {dest}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
