"""Real child lifecycles for the acceptance wrapper; no Apple service required."""
import importlib.util
from pathlib import Path
import sys
import time
import unittest

FILE=Path(__file__).resolve().parents[2]/'Scripts/record-native-command.py'
spec=importlib.util.spec_from_file_location('bound',FILE);b=importlib.util.module_from_spec(spec);spec.loader.exec_module(b)

class BoundedCommand(unittest.TestCase):
    def check(self,args,limit,expected,kind):
        events=[];t=time.monotonic()
        rc=b.invoke(args,limit,lambda *e:events.append(e),grace=.08)
        self.assertEqual(rc,expected);self.assertEqual([e[0] for e in events],['started',kind])
        self.assertLess(time.monotonic()-t,4)
    def test_real_success(self): self.check([sys.executable,'-c','pass'],3,0,'exit')
    def test_real_nonzero_preserved(self): self.check([sys.executable,'-c','raise SystemExit(9)'],3,9,'exit')
    def test_missing_tool(self): self.check(['/not-a-real-tool-record-proof'],3,127,'launch-error')
    def test_real_hung_required_command(self):
        self.check([sys.executable,'-c','import time, signal; signal.signal(signal.SIGTERM,signal.SIG_IGN); time.sleep(15)'],
                   .2,124,'timeout')
