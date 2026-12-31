# Adapted from Coletronix/mbot2-ble examples/hello.py (MIT).
import time
import cyberpi
import event

RUN = "__BRIDGE_RUN__"


@event.start
def on_start():
    cyberpi.led.on(0, 255, 0)
    cyberpi.display.clear()
    cyberpi.display.show_label("Beispiel A", 16, "center")
    number = 1
    while True:
        print("A", RUN, number)
        number += 1
        time.sleep(1)
