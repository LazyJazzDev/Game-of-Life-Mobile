#!/usr/bin/env python3
"""Read-only AGC hosted-policy release check. Never outputs reviewer credentials."""
import json
import os
import sys
from urllib.parse import parse_qs, urlencode, urlparse
from urllib.request import Request, urlopen

BASE = 'https://connect-api.cloud.huawei.com/api'
APP_ID = '6917618515284855118'


def validate(info):
    agreement = str(info.get('privacyAgreementId') or '').strip()
    policy = urlparse(info.get('privacyPolicy') or '')
    linked = parse_qs(policy.query).get('agreementId', [])
    if not agreement:
        raise ValueError('Hosted privacy agreement is not associated with this version')
    if (policy.scheme != 'https' or
            policy.hostname != 'agreement-drcn.hispace.dbankcloud.cn' or
            linked != [agreement]):
        raise ValueError('Hosted privacy URL and associated agreement ID do not match')
    return {'appId': APP_ID, 'version': info.get('versionNumber'),
            'releaseState': info.get('releaseState'),
            'privacyAgreementId': agreement, 'privacyPolicy': policy.geturl(),
            'associationCheck': 'passed'}


def main():
    with open(os.environ['AGC_CREDENTIALS_FILE']) as f:
        credentials = json.load(f)
    payload = {'grant_type': 'client_credentials',
               'client_id': credentials['client_id'],
               'client_secret': credentials['client_secret']}
    request = Request(BASE + '/oauth2/v1/token', json.dumps(payload).encode(),
                      {'Content-Type': 'application/json'})
    with urlopen(request, timeout=60) as response:
        token = json.load(response)['access_token']
    request = Request(BASE + '/publish/v3/app-info?' + urlencode({'appId': APP_ID}),
                      headers={'Authorization': 'Bearer ' + token,
                               'client_id': credentials['client_id']})
    with urlopen(request, timeout=60) as response:
        data = json.load(response)
    if data.get('ret', {}).get('code') != 0:
        raise ValueError('AGC app-info request failed')
    print(json.dumps(validate(data['appInfo']), ensure_ascii=False, indent=2))


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        # Do not emit API responses, tokens, or credential contents on errors.
        print('Privacy preflight failed: ' +
              (str(error) if isinstance(error, ValueError) else type(error).__name__),
              file=sys.stderr)
        sys.exit(1)
