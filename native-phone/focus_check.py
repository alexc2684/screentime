"""On-demand, local Dayflow review. No screenshots, OCR text or per-frame logs saved."""
import argparse
import concurrent.futures
import datetime as dt
import itertools
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys

ROOT = Path.home() / 'Library/Application Support/Dayflow'
RECORDINGS = ROOT / 'recordings'
# Calibrated for this Mac's Brave/Codex layout at 1662 x 1080. Ignore tab titles.
ADDRESS = {
    'Gmail': r'mail[.,]goo|mail/u/|#inbox',
    'Slides': r'/presen|googl.{0,6}/pre',
    'Docs': r'/docum',
    'Calendar': r'calendar[.,]goo',
    'Sheets': r'/spreadsheet',
    'Drive': r'drive[.,]goo',
    'Lab': r'pipette|fisher|scientific|sigmaaldrich',
    'Claude': r'claude[.,]ai|anthropic|accounts.google',
    'Other': r'linkedin|slack[.,]com|notion[.,]|rsc.org',
}
TOPICS = {
    'finance': r'projec|revenue|financial|forecast|bootstrap|raise|cash flow',
    'lab': r'rhod|plate|calib|pipett|little dipper|gantry|protocol',
    'deck': r'deck|pitch|slides',
    'time': r'phone|dayflow|time track',
}

def classify(tsv):
    addr, topic, app = [], [], []
    for line in tsv.splitlines()[1:]:
        row = line.split('\t')
        if len(row) < 12:
            continue
        x, y = int(row[6]), int(row[7])
        if 375 < x < 1700 and 108 <= y < 162:
            addr.append(row[11])
        if 355 < x < 1310 and 48 <= y < 100:
            topic.append(row[11])
        if x < 320 and (y < 40 or 106 <= y < 177):
            app.append(row[11])
    app = ' '.join(app)
    if 'codex' in app or 'chatgpt' in app:
        for key, pattern in TOPICS.items():
            if re.search(pattern, ' '.join(topic)):
                return 'AI-' + key
        return 'AI'
    for key, pattern in ADDRESS.items():
        if re.search(pattern, ''.join(addr)):
            return key
    return 'Slack' if 'slack' in app else '?'

def frames(rows):
    for path, parts in itertools.groupby(rows, key=lambda v: v[1]):
        file = Path(path)
        if (file.resolve().parent != RECORDINGS.resolve() or file.is_symlink()
                or not re.fullmatch(r'\d{8}_\d+\.mp4', file.name) or not file.is_file()):
            continue
        stamps = {idx: ts for ts, _, idx in parts if 0 <= idx < 10000}
        if not stamps:
            continue
        cmd = ['ffmpeg', '-loglevel', 'error', '-nostdin', '-protocol_whitelist', 'file',
               '-threads', '2', '-i', str(file), '-vf', 'crop=iw:180:0:0,scale=2240:244,format=gray',
               '-frames:v', str(max(stamps)+1), '-f', 'rawvideo', '-']
        with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
            for i in range(max(stamps)+1):
                data = proc.stdout.read(2240*244)
                if len(data) < 2240*244:
                    break
                if i in stamps:
                    yield stamps[i], b'P5\n2240 244\n255\n' + data

def read_header(pair):
    ts, frame = pair
    result = subprocess.run(['tesseract', 'stdin', 'stdout', '--psm', '11', 'tsv'],
                            input=frame, capture_output=True, check=True, timeout=20,
                            env=dict(os.environ, OMP_THREAD_LIMIT='1'))
    return ts, classify(result.stdout.decode(errors='ignore').lower())

def summarize(rows):
    def clock(t):
        return dt.datetime.fromtimestamp(t).strftime('%H:%M:%S')
    print('Sampled', clock(rows[0][0]), 'to', clock(rows[-1][0]), 'local time')
    print('Recognized', sum(tag != '?' for _, tag in rows), 'of', len(rows), 'samples')
    print('Visits group matching samples no more than 60 seconds apart.')
    for target in ['Gmail', 'AI-finance']:
        visits = []
        for ts, tag in rows:
            if tag != target:
                continue
            if not visits or ts - visits[-1][-1] > 60:
                visits.append([])
            visits[-1].append(ts)
        print(target, len(visits), 'visits,', sum(len(v) > 1 for v in visits), 'with multiple samples')
    ai = [(t, label) for t, label in rows if label.startswith('AI-')]
    changes = [(t,a,b) for (s,a),(t,b) in zip(ai,ai[1:]) if t-s <= 30 and a != b]
    print(len(changes), 'rapid AI topic changes (within 30 seconds, including related work)')
    for t,a,b in changes:
        print(clock(t), a, 'to', b)
    known = [(t, label) for t, label in rows if label != '?']
    for (s,a),(t,b) in zip(known,known[1:]):
        if a == 'AI-finance' and b == 'Gmail' and t-s <= 30:
            resume = next((k for k,v in known if k > t and v == 'AI-finance'), None)
            print('Finance to Gmail at', clock(t), 'next finance sample', clock(resume) if resume else 'unknown')
    print('Estimates from visible headers only. App changes do not prove a distraction or time lost.')

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('date', nargs='?', default=dt.date.today().isoformat(), help='Local YYYY-MM-DD')
    parser.add_argument('start', nargs='?', default='00:00')
    parser.add_argument('end', nargs='?', default='23:59:59')
    args = parser.parse_args()
    day = dt.date.fromisoformat(args.date)
    t0, t1 = [int(dt.datetime.combine(day,dt.time.fromisoformat(v)).timestamp()) for v in (args.start,args.end)]
    if t1 <= t0 or not all(shutil.which(x) for x in ['ffmpeg','tesseract']):
        parser.error('Choose a single day with start before end. Install ffmpeg and tesseract first.')
    db = sqlite3.connect((ROOT/'chunks.sqlite').as_uri()+'?mode=ro', uri=True)
    try:
        rows = db.execute('''SELECT captured_at,file_path,frame_index FROM screenshots
            WHERE captured_at BETWEEN ? AND ? AND is_deleted=0 AND frame_index IS NOT NULL
            ORDER BY captured_at''',(t0,t1)).fetchall()
    finally:
        db.close()
    samples = []
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        it = frames(rows)
        while batch := list(itertools.islice(it, 24)):
            samples.extend(pool.map(read_header,batch))
    if not samples or all(v == '?' for _,v in samples):
        sys.exit('No readable Dayflow headers in this range. Usage is unknown.')
    summarize(samples)

if __name__ == '__main__':
    main()
