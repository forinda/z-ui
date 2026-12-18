# Writes encrypted PDFs with the Standard handler and the empty user
# password: R4 (AESV2, 128-bit) and R6 (AESV3, 256-bit).
import sys, os, hashlib, struct
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
PAD=bytes.fromhex('28BF4E5E4E758A4164004E56FFFA01082E2E00B6D0683E802F0CA9FE6453697A')
def aes_cbc(k, iv, d):
    e=Cipher(algorithms.AES(k),modes.CBC(iv)).encryptor(); return e.update(d)+e.finalize()
def pkcs(d): n=16-len(d)%16; return d+bytes([n])*n
def rc4(k,d):
    S=list(range(256)); j=0
    for i in range(256): j=(j+S[i]+k[i%len(k)])%256; S[i],S[j]=S[j],S[i]
    i=j=0; o=bytearray()
    for c in d:
        i=(i+1)%256; j=(j+S[i])%256; S[i],S[j]=S[j],S[i]; o.append(c^S[(S[i]+S[j])%256])
    return bytes(o)
def h2b(pw, salt, udata=b''):
    K=hashlib.sha256(pw+salt+udata).digest(); r=0
    while True:
        E=aes_cbc(K[:16],K[16:32],(pw+K+udata)*64)
        K=[hashlib.sha256,hashlib.sha384,hashlib.sha512][sum(E[:16])%3](E).digest(); r+=1
        if r>=64 and E[-1]<=r-32: return K[:32]
ID=bytes.fromhex('8a1f00c3b2d4e5f60718293a4b5c6d7e')
def build(rev, out):
    objs={}
    content=b'BT /F1 24 Tf 20 50 Td (Secret page) Tj ET 0 0 1 rg 20 10 60 20 re f'
    P=-3904
    if rev==4:
        O=hashlib.sha256(b'owner').digest()
        k=hashlib.md5(PAD+O+struct.pack('<i',P)+ID).digest()
        for _ in range(50): k=hashlib.md5(k[:16]).digest()
        x=rc4(k,hashlib.md5(PAD+ID).digest())
        for i in range(1,20): x=rc4(bytes(b^i for b in k),x)
        U=x+bytes(16)
        def enc(num,d):
            ok=hashlib.md5(k+struct.pack('<I',num)[:3]+b'\0\0'+b'sAlT').digest()
            iv=os.urandom(16); return iv+aes_cbc(ok,iv,pkcs(d))
        encd=b'<< /Filter /Standard /V 4 /R 4 /Length 128 /P %d /O <%s> /U <%s> /CF << /StdCF << /CFM /AESV2 /AuthEvent /DocOpen /Length 16 >> >> /StmF /StdCF /StrF /StdCF >>'%(P,O.hex().encode(),U.hex().encode())
    else:
        fk=os.urandom(32); vs=os.urandom(8); ks=os.urandom(8)
        U=h2b(b'',vs)+vs+ks
        UE=aes_cbc(h2b(b'',ks),bytes(16),fk)
        O=os.urandom(48); OE=os.urandom(32); Perms=os.urandom(16)
        def enc(num,d):
            iv=os.urandom(16); return iv+aes_cbc(fk,iv,pkcs(d))
        encd=b'<< /Filter /Standard /V 5 /R 6 /Length 256 /P %d /O <%s> /U <%s> /OE <%s> /UE <%s> /Perms <%s> /CF << /StdCF << /CFM /AESV3 /AuthEvent /DocOpen /Length 32 >> >> /StmF /StdCF /StrF /StdCF >>'%(P,O.hex().encode(),U.hex().encode(),OE.hex().encode(),UE.hex().encode(),Perms.hex().encode())
    title=enc(6,b'Encrypted R%d'%rev)
    sc=enc(4,content)
    objs[1]=b'<< /Type /Catalog /Pages 2 0 R >>'
    objs[2]=b'<< /Type /Pages /Kids [3 0 R] /Count 1 >>'
    objs[3]=b'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 80] /Contents 4 0 R /Resources << /Font << /F1 7 0 R >> >> >>'
    objs[4]=b'<< /Length %d >>\nstream\n'%len(sc)+sc+b'\nendstream'
    objs[5]=encd
    objs[6]=b'<< /Title <%s> >>'%title.hex().encode()
    objs[7]=b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>'
    out_b=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); offs={}
    for n in sorted(objs):
        offs[n]=len(out_b); out_b+=b'%d 0 obj\n'%n+objs[n]+b'\nendobj\n'
    x=len(out_b)
    out_b+=b'xref\n0 8\n0000000000 65535 f \n'+b''.join(b'%010d 00000 n \n'%offs[n] for n in range(1,8))
    out_b+=b'trailer\n<< /Size 8 /Root 1 0 R /Info 6 0 R /Encrypt 5 0 R /ID [<%s> <%s>] >>\nstartxref\n%d\n%%%%EOF\n'%(ID.hex().encode(),ID.hex().encode(),x)
    open(out,'wb').write(out_b)
build(4, sys.argv[1]); build(6, sys.argv[2])
