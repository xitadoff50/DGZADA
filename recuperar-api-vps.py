#!/usr/bin/env python3
"""Execute SOMENTE na sua VPS. Exibe o token apenas no seu terminal."""
import json
import subprocess

print('URL configurada no projeto (confirme seu proxy):')
print('LICENSE_API_BASE_URL=https://187.124.131.19.sslip.io/license/v1')
ids = subprocess.check_output(['docker','ps','-q','--filter','publish=8092'], text=True).split()
if not ids:
    raise SystemExit('Nenhum container publicando 8092. Rode: sudo ss -ltnp | grep :8092 — envie apenas o nome do processo, sem segredos.')
for identifier in ids:
    container = json.loads(subprocess.check_output(['docker','inspect',identifier], text=True))[0]
    values = dict(value.split('=',1) for value in container['Config'].get('Env',[]) if '=' in value)
    candidates = [(key,value) for key,value in values.items()
                  if key.upper() in {'LICENSE_API_TOKEN','API_TOKEN','LICENSE_TOKEN','APP_API_TOKEN','CLIENT_API_TOKEN'}]
    print('Servico:',container['Name'].lstrip('/'))
    if len(candidates)==1:
        print('Variavel original:',candidates[0][0])
        print('LICENSE_API_TOKEN='+candidates[0][1])
    elif candidates:
        print('Mais de um candidato: confirme qual o servidor usa para X-API-Token:')
        for key,value in candidates: print(key+'='+value)
    else:
        print('Nenhum token reconhecido. Nomes de variaveis relacionadas (valores ocultos):')
        print(', '.join(key for key in values if any(word in key.upper() for word in ('TOKEN','LICENSE','API'))))
print('Copie o token apenas para o campo Secret do Codemagic; nao envie este resultado ao chat.')
