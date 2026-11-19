import re,os,sys,json,collections
root='/Users/dhardy/Dev/Kromora/Sources/KromoraKit'
files=[]
for d,_,fs in os.walk(root):
    for f in fs:
        if f.endswith('.swift'): files.append(os.path.relpath(os.path.join(d,f),root))
decl=re.compile(r'^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|package|final|indirect|nonisolated|open)\s+)*(?:struct|class|enum|protocol|actor|typealias)\s+([A-Z]\w*)',re.M)
t2f={}
src={}
for f in files:
    s=open(os.path.join(root,f)).read()
    src[f]=s
    for m in decl.finditer(s):
        # only top-level (col 0) declarations count as owned types
        line=s[s.rfind('\n',0,m.start())+1:m.end()]
        t=m.group(1)
        if not re.match(r'^\s',line.replace('@','@')) or True:
            t2f.setdefault(t,set()).add(f)
# top-level only: indent==0
t2f={}
for f in files:
    for m in re.finditer(r'^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|package|final|indirect|nonisolated)\s+)*(?:struct|class|enum|protocol|actor|typealias)\s+([A-Z]\w*)',src[f],re.M):
        t2f.setdefault(m.group(1),set()).add(f)
# also extensions: file->extended types ignored
edges=collections.defaultdict(set)
tok=re.compile(r'\b[A-Z]\w+\b')
for f in files:
    body=re.sub(r'//.*','',src[f])
    for t in set(tok.findall(body)):
        if t in t2f:
            for g in t2f[t]:
                if g!=f: edges[f].add(g)
json.dump({'files':files,'edges':{k:sorted(v) for k,v in edges.items()},'t2f':{k:sorted(v) for k,v in t2f.items()}},open(os.environ['S']+'/graph.json','w'))
print(len(files),len(t2f),sum(len(v) for v in edges.values()))
