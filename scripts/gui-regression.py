"""Run release regressions on the actual signed GUI archive with synthetic data only."""
import argparse
import json
import mimetypes
from pathlib import Path
import runpy
import tarfile
from urllib.parse import urlsplit

from playwright.sync_api import expect, sync_playwright

HERE = Path(__file__).resolve().parent
BASE = 'http://127.0.0.1:18768'


def inventory(partial):
    wizard = dict(logged_in=True, node_configured=True, user_email='test@example.com',
                  user_id='156', tenant_id='152', node_id='123456')
    peers = [dict(node_id=str(710000+i), node_name=f'Unmatched-{i}',
                  overlay=f'10.20.30.{i}', routed=True) for i in range(1, 29)]
    node = dict(node_id='123456', machine_id='local', state='RUNNING', driver='gnb',
                overlay_ip='10.12.13.1', peers=peers, routes_ok=True, configured=True,
                process_up=True, tun_up=True)
    rows = [dict(node_id='123456', node_name='Home', machine_id='local', machine_bound=True, online=True)]
    if not partial:
        rows.append(dict(node_id='456789', node_name='Spare', online=False))
    return {
        '/wizard/state': wizard, '/experience/state': dict(state='READY', node=node, wizard=wizard),
        '/node-status': node, '/config/identity': dict(node_id='123456', node_name='Home', driver='gnb'),
        '/experience/capabilities': dict(form='pc', platform='darwin', features={}),
        '/nodes': {'nodes': rows}, '/user/tenants/': [], '/user/tenants': [],
        '/social/friends/all/nodes': {'friends_nodes': []},
        '/route/data': {'connected_pairs': [], 'routes': []},
        '/acceleration/status': {'config': {}, 'runtime': {}}, '/utc/status': {'enabled': True},
    }


def ownership(page):
    expect(page.get_by_text('其他设备（仅查看）', exact=True)).to_have_count(0)
    expect(page.get_by_text('待确认归属的设备', exact=True)).to_have_count(0)
    expect(page.locator('.ex-shell')).not_to_contain_text('Unmatched-')
    expect(page.locator('.ex-main')).not_to_contain_text('10.20.30.')


def rename(page):
    expect(page.get_by_role('button', name='修改名称', exact=True)).to_be_visible()
    expect(page.get_by_text('设备网络设置', exact=True)).to_have_count(0)


def utc(page):
    panel = page.locator('section[aria-label="UTC 组网加速"]')
    expect(panel.get_by_text('管理连接', exact=True)).to_be_visible()
    expect(panel.get_by_role('switch')).to_be_visible()


CHECKS = {'lite-peer-ownership': ownership, 'lite-rename': rename, 'lite-utc': utc}


def exercise(browser, files, partial):
    data = inventory(partial)
    errors, requested = [], set()

    def respond(route):
        url = urlsplit(route.request.url)
        path = url.path.removeprefix('/gui') if url.path.startswith('/gui/api/') else url.path
        if not route.request.url.startswith(BASE + '/'):
            return route.abort()
        if path.startswith('/api/v1/'):
            key = path[len('/api/v1'):]
            requested.add(key)
            return route.fulfill(json={'success': True, 'data': data.get(key, {}), 'code': 200})
        name = 'gui/index.html' if path == '/gui/lite' else path.lstrip('/')
        if name not in files:
            return route.fulfill(status=404, body='')
        mime = 'application/javascript' if name.endswith('.js') else mimetypes.guess_type(name)[0]
        route.fulfill(body=files[name], content_type=mime or 'application/octet-stream')

    context = browser.new_context(viewport=dict(width=1160, height=740), service_workers='block')
    try:
        context.route('**/*', respond)
        context.route_web_socket('**/*', lambda ws: ws.close())
        page = context.new_page()
        page.on('pageerror', lambda exc: errors.append(str(exc)))
        page.goto(BASE + '/gui/lite', wait_until='domcontentloaded', timeout=15000)
        expect(page.locator('.ex-nav-item')).to_have_count(len(data['/nodes']['nodes']))
        expect(page.locator('.ex-nav-item[aria-current=true]')).to_contain_text('Home')
        expect(page.locator('.ex-shell[aria-busy=true]')).to_have_count(0)
        for key, check in CHECKS.items():
            check(page)
            print('PASS', key, 'partial' if partial else 'full', flush=True)
        if errors or not {'/nodes', '/experience/state'} <= requested:
            raise ValueError(f'Incomplete runtime check: {errors}, requests={sorted(requested)}')
    finally:
        context.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('directory', type=Path)
    parser.add_argument('--pub', type=Path, required=True)
    parser.add_argument('--receipt', type=Path, required=True)
    args = parser.parse_args()
    checks = json.loads((HERE / 'gui-regressions.json').read_text())
    if [row['id'] for row in checks] != list(CHECKS):
        raise ValueError('Every historical regression must have a matching executable check')
    tool = runpy.run_path(str(HERE / 'package-release-v2.py'))
    pub = tool['decode_key'](args.pub.read_text())
    with tool['signing'](public_key=pub) as (_, verify):
        product, candidate, archive = tool['read_package'](args.directory, verify)
    if product != 'mynet-gui':
        raise ValueError('Expected mynet-gui')
    with tarfile.open(archive) as tar:
        files = {m.name: tar.extractfile(m).read() for m in tar if m.isfile() and m.name.startswith('gui/')}
    with sync_playwright() as pw:
        browser = pw.chromium.launch()
        for partial in (False, True):
            exercise(browser, files, partial)
        browser.close()
    args.receipt.write_text(json.dumps({'sha256': candidate['sha256'], 'checks': list(CHECKS),
                                        'inventories': ['full', 'partial']}) + '\n')


if __name__ == '__main__':
    main()
