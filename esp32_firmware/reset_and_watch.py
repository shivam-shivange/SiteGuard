"""Reset the ESP32-CAM over serial and watch its boot log until it is streaming.

Exit codes:
    0  Wi-Fi connected and frames are being accepted by the server
    1  serial port could not be opened
    2  Wi-Fi never connected (wrong SSID/password, 5 GHz or WPA3 hotspot)
    3  Wi-Fi connected but frame uploads fail (server down or firewall)
    4  camera sensor failed to initialise
"""
import sys
import time
import serial

port = sys.argv[1] if len(sys.argv) > 1 else "COM7"
timeout = float(sys.argv[2]) if len(sys.argv) > 2 else 60
baud = 115200

# After Wi-Fi connects, uploads are silent on success, so wait this long
# for "[HTTP]" errors before declaring the stream healthy.
SETTLE_SECONDS = 8

try:
    ser = serial.Serial(port, baud, timeout=1)
except Exception as e:
    print(f"[!] Could not open {port}: {e}")
    print("    Close Arduino IDE / any serial monitor using the port and retry.")
    sys.exit(1)

# Pulse RTS (wired to EN on FTDI/ESP32-CAM-MB boards) with DTR high so the
# chip reboots into the normal firmware instead of the bootloader.
ser.dtr = False
ser.rts = True
time.sleep(0.2)
ser.rts = False
print(f"[*] ESP32 reset on {port}, watching boot log for up to {timeout:.0f}s...\n")

deadline = time.time() + timeout
connected_at = None
http_errors = 0
camera_failed = False

with ser:
    while time.time() < deadline:
        line = ser.readline().decode("utf-8", errors="replace")
        if line:
            print(line, end="")
            if "Connected successfully" in line:
                connected_at = time.time()
            elif "[HTTP]" in line:
                http_errors += 1
            elif "Retrying camera init" in line:
                camera_failed = True

        if connected_at and time.time() - connected_at >= SETTLE_SECONDS:
            break

print()
if connected_at is None:
    if camera_failed:
        sys.exit(4)
    sys.exit(2)
if http_errors:
    sys.exit(3)
sys.exit(0)
