# Adapted from Coletronix/mbot2-ble examples/hello.py (MIT).
import time
import cyberpi
import event

RUN = "__BRIDGE_RUN__"


@event.start
def on_start():
    cyberpi.led.on(0, 80, 255)
    cyberpi.display.clear()
    cyberpi.display.show_label("Beispiel B", 16, "center")
    number = 1
    while True:
        print("B", RUN, number)
        number += 1
        time.sleep(1)
