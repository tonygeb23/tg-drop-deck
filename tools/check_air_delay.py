"""How late the on air mix is in your ears with Ctrl+Shift+H, measured.

    python tools/check_air_delay.py

A click goes into the on air mix only, out through a real send into VB-CABLE,
back through the confidence feed and out of a real card heard by loopback, on
Ordinary and on Quick. Inaudible. 31 December 2026: 411 ms and 132.
"""
import os,sys,time,random
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_voice_delay as v, numpy as np
from dropdeck import speed,mixer,send,fastaudio
from dropdeck.sources import SourceGroup
def run(choice):
    speed.save(choice=choice)
    oi,_=v.find(mixer.output_devices(),"Speakers (Realtek(R) Audio)"); cb,_=v.find(mixer.output_devices(),v.CABLE_IN)
    g=mixer.MixerGroup(bank_devices={b:oi for b in range(1,5)})
    s=send.Send(device=cb,open_stream=False)
    st=[0]
    class Click:
        output_rate=g.samplerate
        def read(self,n): return np.zeros((n,2),np.float32)
        def read_air(self,n):
            o=np.zeros((n,2),np.float32)
            if st[0]: st[0]=0; o[:24]=.02; pressed.append(time.perf_counter())
            return o
    pressed=[];heard=[]
    grp=SourceGroup(mic=Click(),sources=[]); grp.extras.append(s.confidence)
    m=g.primary; m.air_source=grp; m.monitor_source=grp; m.send_tap=s.bus
    s.confidence.start(); s.start()
    far=fastaudio.FastInput("Speakers (Realtek(R) Audio)",48000,None,loopback=True)
    def c(i,n,clk,_):
        q=np.flatnonzero(np.abs(i[:,0])>.002)
        if len(q): heard.append(clk+q[0]/far.samplerate)
    far._callback=c; far.start(); time.sleep(2.5); r=[]
    for _ in range(20):
        del pressed[:],heard[:]; st[0]=1; time.sleep(.6+random.uniform(0,.03))
        if pressed and heard: r.append((heard[0]-pressed[0])*1000)
    print(choice,"on air sound in your ears %.0f ms (worst %.0f, %d heard)"%(np.median(r) if r else -1,max(r) if r else -1,len(r)),"send",s.is_open if hasattr(s,'is_open') else '',s.last_error,"starved",getattr(s,'starved',None),"prime",s._prime_frames,flush=True)
    far.close(); s.close(); g.close()
for c in("ordinary","quick"): run(c)
