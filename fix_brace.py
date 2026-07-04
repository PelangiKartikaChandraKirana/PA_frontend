import re

file_path = "lib/pages/camera_presensi_page.dart"
with open(file_path, "r") as f:
    content = f.read()

# Add a closing brace before class _ProgressArcPainter
content = content.replace("class _ProgressArcPainter extends CustomPainter {", "}\n\nclass _ProgressArcPainter extends CustomPainter {")

with open(file_path, "w") as f:
    f.write(content)
