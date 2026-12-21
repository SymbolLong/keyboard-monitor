"""One-time local setup. Requires Python cryptography. Private key stays off disk outside Keychain."""
import datetime as dt
from pathlib import Path
import subprocess as sp
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization as enc
from cryptography.hazmat.primitives.asymmetric import rsa

name = sp.check_output(["/bin/sh", Path(__file__).with_name("chip.sh")], text=True).strip()
chain = Path.home() / "Library/Keychains/login.keychain-db"
security = "/usr/bin/security"
check = sp.run([security,"find-certificate","-c",name,chain], capture_output=True)
if check.returncode == 0:
    raise SystemExit(f"{name} already exists. No changes made.")
if check.returncode != 44:
    raise SystemExit(check.stderr.decode())

key = rsa.generate_private_key(public_exponent=65537, key_size=3072)
subject = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME,name)])
now = dt.datetime.now(dt.timezone.utc)
end = now.replace(day=28 if now.month == 2 and now.day == 29 else now.day, year=now.year+10)
cert = (x509.CertificateBuilder().subject_name(subject).issuer_name(subject)
        .public_key(key.public_key()).serial_number(x509.random_serial_number())
        .not_valid_before(now-dt.timedelta(minutes=5)).not_valid_after(end)
        .add_extension(x509.BasicConstraints(ca=False,path_length=None),critical=True)
        .add_extension(x509.KeyUsage(True,False,False,False,False,False,False,None,None),critical=True)
        .add_extension(x509.ExtendedKeyUsage([x509.ExtendedKeyUsageOID.CODE_SIGNING]),critical=True)
        .sign(key,hashes.SHA256()))
pem = cert.public_bytes(enc.Encoding.PEM) + key.private_bytes(
    enc.Encoding.PEM,enc.PrivateFormat.TraditionalOpenSSL,enc.NoEncryption())
sp.run([security,"import","/dev/stdin","-k",chain,"-f","pemseq","-x","-T","/usr/bin/codesign"],
       input=pem,check=True)
print(name, "expires", end.date())
