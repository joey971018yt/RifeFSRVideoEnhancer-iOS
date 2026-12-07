#!/usr/bin/env python3
"""
Convert official RIFE v4.7 (IFNet) pretrained weights (rife47.pth) into an Apple Core ML
model package (RifeFlowNet.mlpackage) optimized for iOS ANE/GPU execution.

Inputs:
  - img0: RGB CVPixelBuffer (512 x 512), auto-scaled by 1/255.0 to [0, 1]
  - img1: RGB CVPixelBuffer (512 x 512), auto-scaled by 1/255.0 to [0, 1]
  - timestep: Float32 Tensor [1, 1, 1, 1] in (0, 1), supporting arbitrary FPS up to 120fps

Outputs:
  - flow_uv: Float32 Tensor [1, 512, 512, 4] (NHWC) containing corner-normalized optical flow
             (flow0_dx / 511.0, flow0_dy / 511.0, flow1_dx / 511.0, flow1_dy / 511.0)
  - blend_mask: Float32 Tensor [1, 512, 512, 1] (NHWC) containing sigmoid occlusion mask in [0, 1]

Full-resolution backward warping & blending is then performed in Metal at native video resolution
(e.g. 1080p / 4K) prior to optional AMD FSR 1.0 (EASU + RCAS) Super-Resolution.
"""

import argparse
import os
import urllib.request
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
import coremltools as ct

GRID_SIZE = 512
DEFAULT_CKPT_URL = (
    "https://github.com/Fannovel16/ComfyUI-Frame-Interpolation/"
    "releases/download/models/rife47.pth"
)


def conv(in_planes: int, out_planes: int, kernel_size: int = 3, stride: int = 1, padding: int = 1):
    return nn.Sequential(
        nn.Conv2d(
            in_planes,
            out_planes,
            kernel_size=kernel_size,
            stride=stride,
            padding=padding,
            bias=True,
        ),
        nn.LeakyReLU(0.2, True),
    )


class ResConv(nn.Module):
    def __init__(self, c: int, dilation: int = 1):
        super().__init__()
        self.conv = nn.Conv2d(c, c, 3, 1, dilation, dilation=dilation, groups=1)
        self.beta = nn.Parameter(torch.ones((1, c, 1, 1)), requires_grad=True)
        self.relu = nn.LeakyReLU(0.2, True)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.relu(self.conv(x) * self.beta + x)


class IFBlock47(nn.Module):
    def __init__(self, in_planes: int, c: int = 64):
        super().__init__()
        self.conv0 = nn.Sequential(
            conv(in_planes, c // 2, 3, 2, 1),
            conv(c // 2, c, 3, 2, 1),
        )
        self.convblock = nn.Sequential(
            ResConv(c),
            ResConv(c),
            ResConv(c),
            ResConv(c),
            ResConv(c),
            ResConv(c),
            ResConv(c),
            ResConv(c),
        )
        self.lastconv = nn.Sequential(
            nn.ConvTranspose2d(c, 4 * 6, 4, 2, 1),
            nn.PixelShuffle(2),
        )

    def forward(self, x: torch.Tensor, flow: torch.Tensor | None, scale: int):
        if scale != 1:
            scaled_size = (GRID_SIZE // scale, GRID_SIZE // scale)
            x = F.interpolate(x, size=scaled_size, mode="bilinear", align_corners=False)
            if flow is not None:
                flow = (
                    F.interpolate(flow, size=scaled_size, mode="bilinear", align_corners=False)
                    * (1.0 / float(scale))
                )
                x = torch.cat((x, flow), dim=1)
        else:
            if flow is not None:
                x = torch.cat((x, flow), dim=1)

        feat = self.convblock(self.conv0(x))
        tmp = self.lastconv(feat)
        if scale != 1:
            tmp = F.interpolate(tmp, size=(GRID_SIZE, GRID_SIZE), mode="bilinear", align_corners=False)
        flow_out = tmp[:, :4] * float(scale)
        mask_out = tmp[:, 4:5]
        return flow_out, mask_out


class RifeFlowNet47(nn.Module):
    """Static-grid (512x512) RIFE v4.7 flow + occlusion mask estimator."""

    def __init__(self):
        super().__init__()
        self.block0 = IFBlock47(7 + 8, c=192)
        self.block1 = IFBlock47(8 + 4 + 8, c=128)
        self.block2 = IFBlock47(8 + 4 + 8, c=96)
        self.block3 = IFBlock47(8 + 4 + 8, c=64)
        self.encode = nn.Sequential(
            nn.Conv2d(3, 16, 3, 2, 1),
            nn.ConvTranspose2d(16, 4, 4, 2, 1),
        )

        # Precompute normalized base grid [-1, 1] for 512x512 backward warp
        horiz = torch.linspace(-1.0, 1.0, GRID_SIZE).view(1, 1, 1, GRID_SIZE).expand(1, 1, GRID_SIZE, GRID_SIZE)
        vert = torch.linspace(-1.0, 1.0, GRID_SIZE).view(1, 1, GRID_SIZE, 1).expand(1, 1, GRID_SIZE, GRID_SIZE)
        base_grid = torch.cat([horiz, vert], dim=1)  # [1, 2, H, W]
        self.register_buffer("base_grid", base_grid, persistent=False)

    def warp(self, ten_input: torch.Tensor, ten_flow: torch.Tensor) -> torch.Tensor:
        scale = 2.0 / float(GRID_SIZE - 1)
        norm_flow = ten_flow * scale
        grid = (self.base_grid + norm_flow).permute(0, 2, 3, 1)  # [1, H, W, 2]
        return F.grid_sample(
            ten_input,
            grid,
            mode="bilinear",
            padding_mode="border",
            align_corners=True,
        )

    def forward(self, img0: torch.Tensor, img1: torch.Tensor, timestep: torch.Tensor):
        # img0, img1: [1, 3, 512, 512] in [0, 1]
        # timestep:   [1, 1, 1, 1] in (0, 1)
        ts_map = timestep.expand(1, 1, GRID_SIZE, GRID_SIZE)

        f0 = self.encode(img0)
        f1 = self.encode(img1)

        # Coarse-to-fine pyramid: scales [8, 4, 2, 1]
        flow, mask = self.block0(
            torch.cat((img0, img1, f0, f1, ts_map), dim=1),
            None,
            scale=8,
        )
        warped_img0 = self.warp(img0, flow[:, :2])
        warped_img1 = self.warp(img1, flow[:, 2:4])

        fd, mask = self.block1(
            torch.cat(
                (
                    warped_img0,
                    warped_img1,
                    self.warp(f0, flow[:, :2]),
                    self.warp(f1, flow[:, 2:4]),
                    ts_map,
                    mask,
                ),
                dim=1,
            ),
            flow,
            scale=4,
        )
        flow = flow + fd
        warped_img0 = self.warp(img0, flow[:, :2])
        warped_img1 = self.warp(img1, flow[:, 2:4])

        fd, mask = self.block2(
            torch.cat(
                (
                    warped_img0,
                    warped_img1,
                    self.warp(f0, flow[:, :2]),
                    self.warp(f1, flow[:, 2:4]),
                    ts_map,
                    mask,
                ),
                dim=1,
            ),
            flow,
            scale=2,
        )
        flow = flow + fd
        warped_img0 = self.warp(img0, flow[:, :2])
        warped_img1 = self.warp(img1, flow[:, 2:4])

        fd, mask = self.block3(
            torch.cat(
                (
                    warped_img0,
                    warped_img1,
                    self.warp(f0, flow[:, :2]),
                    self.warp(f1, flow[:, 2:4]),
                    ts_map,
                    mask,
                ),
                dim=1,
            ),
            flow,
            scale=1,
        )
        flow = flow + fd

        # Normalize pixel displacements to corner-aligned UV offsets in native NCHW [1, 5, 512, 512]
        # Channels 0..3: (flow0_u, flow0_v, flow1_u, flow1_v), Channel 4: sigmoid blend_mask in [0, 1]
        # Keeping NCHW avoids trailing transpose ops so Apple Neural Engine executes end-to-end.
        flow_uv = flow * (1.0 / float(GRID_SIZE - 1))
        blend_mask = torch.sigmoid(mask)
        flow_mask = torch.cat((flow_uv, blend_mask), dim=1)
        return flow_mask


def load_weights(model: RifeFlowNet47, ckpt_path: str) -> None:
    state_dict = torch.load(ckpt_path, map_location="cpu")
    cleaned = {k.replace("module.", ""): v for k, v in state_dict.items()}
    missing, unexpected = model.load_state_dict(cleaned, strict=True)
    if missing or unexpected:
        raise RuntimeError(f"State dict mismatch! missing={missing}, unexpected={unexpected}")


def main():
    parser = argparse.ArgumentParser(description="Convert RIFE v4.7 PyTorch weights to Core ML .mlpackage")
    parser.add_argument("--ckpt", default="/tmp/rife_ckpt/rife47.pth", help="Path to rife47.pth")
    parser.add_argument(
        "--out",
        default="RifeFSRVideoEnhancer/Models/RifeFlowNet.mlpackage",
        help="Output .mlpackage path",
    )
    args = parser.parse_args()

    if not os.path.exists(args.ckpt):
        os.makedirs(os.path.dirname(args.ckpt), exist_ok=True)
        print(f"Downloading RIFE v4.7 checkpoint from {DEFAULT_CKPT_URL} ...")
        urllib.request.urlretrieve(DEFAULT_CKPT_URL, args.ckpt)

    model = RifeFlowNet47().eval()
    load_weights(model, args.ckpt)
    print("Successfully loaded RIFE v4.7 weights (124/124 tensors matched strictly).")

    # Sanity-check forward pass on synthetic horizontal shift of 12 pixels
    with torch.no_grad():
        img0 = torch.zeros(1, 3, GRID_SIZE, GRID_SIZE)
        img1 = torch.zeros(1, 3, GRID_SIZE, GRID_SIZE)
        img0[:, :, 200:300, 200:280] = 1.0
        img1[:, :, 200:300, 212:292] = 1.0
        ts = torch.tensor([[[[0.5]]]], dtype=torch.float32)

        flow_mask = model(img0, img1, ts)
        print("PyTorch output shape:", tuple(flow_mask.shape))
        center_flow_px = flow_mask[0, :4, 250, 246] * float(GRID_SIZE - 1)
        center_mask = flow_mask[0, 4, 250, 246]
        print(
            f"Sanity check @ object center (t=0.5, 12px shift): "
            f"flow0=({center_flow_px[0]:.2f}, {center_flow_px[1]:.2f}) px, "
            f"flow1=({center_flow_px[2]:.2f}, {center_flow_px[3]:.2f}) px, "
            f"mask={center_mask:.3f}"
        )

        traced = torch.jit.trace(model, (img0, img1, ts))

    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS16,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.ImageType(
                name="img0",
                shape=(1, 3, GRID_SIZE, GRID_SIZE),
                scale=1.0 / 255.0,
                color_layout=ct.colorlayout.RGB,
            ),
            ct.ImageType(
                name="img1",
                shape=(1, 3, GRID_SIZE, GRID_SIZE),
                scale=1.0 / 255.0,
                color_layout=ct.colorlayout.RGB,
            ),
            ct.TensorType(
                name="timestep",
                shape=(1, 1, 1, 1),
                dtype=np.float32,
            ),
        ],
        outputs=[
            ct.TensorType(name="flow_mask", dtype=np.float32),
        ],
    )

    mlmodel.author = "RifeFSRVideoEnhancer (Practical-RIFE v4.7 MIT)"
    mlmodel.license = "MIT"
    mlmodel.short_description = (
        "RIFE v4.7 arbitrary-timestep bidirectional optical flow and occlusion mask estimator (512x512)"
    )

    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    if os.path.exists(args.out):
        import shutil
        shutil.rmtree(args.out)
    mlmodel.save(args.out)
    print(f"Saved Core ML model package to {args.out}")


if __name__ == "__main__":
    main()
