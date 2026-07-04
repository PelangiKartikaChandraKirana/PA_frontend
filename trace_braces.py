import sys

def trace_braces(filename):
    with open(filename, 'r') as f:
        lines = f.readlines()
    
    stack = []
    for i, line in enumerate(lines):
        # strip comments
        line = line.split('//')[0]
        for char in line:
            if char == '{':
                stack.append(i + 1)
            elif char == '}':
                if stack:
                    start = stack.pop()
                    if start == 25:
                        print(f"Class closed at line {i + 1}!")
                else:
                    print(f"Extra brace at line {i + 1}")

    if stack:
        print(f"Unclosed braces opened at: {stack}")

trace_braces("lib/pages/camera_presensi_page.dart")
