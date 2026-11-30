#!/usr/bin/env python3
"""fpga-platform: Vitis 2026.x workspace — platform + Zynq FSBL from custom XSA."""

import os
import sys

import vitis

ws = os.environ.get("FPGA_VITIS_WS")
xsa = os.environ.get("FPGA_XSA")
if not ws or not xsa:
    sys.exit("FPGA_VITIS_WS and FPGA_XSA must be set")
if not os.path.isfile(xsa):
    sys.exit(f"FPGA_XSA not found: {xsa}")

ws = os.path.abspath(ws)
xsa = os.path.abspath(xsa)
os.makedirs(ws, exist_ok=True)

platform_name = "plutosky_platform"
domain_name = "standalone_ps7_cortexa9_0"
app_name = "zynq_fsbl"

print(f"INFO: workspace={ws}")
print(f"INFO: xsa={xsa}")

client = vitis.create_client()
client.set_workspace(ws)

platform_dir = os.path.join(ws, platform_name)
if os.path.isdir(platform_dir):
    print(f"INFO: reusing existing platform at {platform_dir}")
    platform = client.get_component(name=platform_name)
    platform.build()
else:
    platform = client.create_platform_component(
        name=platform_name,
        hw_design=xsa,
        os="standalone",
        cpu="ps7_cortexa9_0",
        domain_name=domain_name,
    )
    # Zynq platforms bundle FSBL inside the platform component (zynq_fsbl + boot BSP).
    platform.build()

readme = os.path.join(ws, "VITIS_WORKSPACE.txt")
with open(readme, "w", encoding="utf-8") as f:
    f.write(f"workspace={ws}\nplatform={platform_name}\napp={app_name}\n")

vitis.dispose()
print("INFO: vitis platform + FSBL build finished")