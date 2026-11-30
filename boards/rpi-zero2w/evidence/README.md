# boards/rpi-zero2w/evidence

Captured board state; same convention as `boards/rpi4-aaos/evidence/`. Files here are not build output: each
is what a running unit reported, and is the only record once the board is powered down.

Capture a report:

    ssh zeno@192.168.51.2 'sudo pizero_verify.sh' | tee boards/rpi-zero2w/evidence/verify_$(date +%F).txt

Commit the report. The four divergences in `boards/rpi-zero2w/README.md` are claims about this hardware; a
dated report turns them into measurements.
