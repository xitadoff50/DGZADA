import os, plistlib
from pathlib import Path
from urllib.parse import urlparse
p=Path('ThreeOneOSFive/Info.plist')
c=plistlib.loads(p.read_bytes())
base=os.environ.get('PATCH_API_BASE_URL','https://187.127.23.11').rstrip('/')
u=urlparse(base)
token=os.environ.get('CATALOG_READ_TOKEN','').strip()
if u.scheme!='https' or not u.hostname or u.username or u.query or u.fragment:
    raise SystemExit('PATCH_API_BASE_URL precisa ser HTTPS.')
if len(token)<32 or any(ch.isspace() for ch in token):
    raise SystemExit('Configure CATALOG_READ_TOKEN com o valor gerado na VPS, não o token do Telegram.')
c.update(PatchAPIBaseURL=base,CatalogReadToken=token,LicenseAPIBaseURL=base+'/license/v1',LicenseAPIToken=token,KeyAuthPending=False)
p.write_bytes(plistlib.dumps(c,sort_keys=False))
print('Catálogo e login KeyAuth pela VPS configurados.')
