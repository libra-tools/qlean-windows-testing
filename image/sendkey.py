import socket,time,sys
key=sys.argv[1].encode(); delay=float(sys.argv[2]); times=int(sys.argv[3]) if len(sys.argv)>3 else 1
time.sleep(delay)
s=socket.socket(socket.AF_UNIX); s.connect('/home/eli/qlean-image-build/build/monitor.sock'); s.settimeout(3)
time.sleep(1)
try: s.recv(65536)
except Exception: pass
for i in range(times):
    s.sendall(b'sendkey '+key+b'\n'); time.sleep(2)
    try: s.recv(65536)
    except Exception: pass
