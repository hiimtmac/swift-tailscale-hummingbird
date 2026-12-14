"""The tcp-bridge live interop scenario: this adapter's Hummingbird/native TCP bridge tests
(BridgeNativeTests) against a pinned Go HTTP peer, over direct and forced-DERP paths, with the
Hello site's assets.

It uses the core's Headscale fixture and harness (swift-tailscale/scripts/interop). The core's live.py
registers it when SWIFT_TAILSCALE_INTEROP_SCENARIOS lists this file, as `make interop` does:

    make interop SCENARIO=tcp-bridge ARGS='--runner <TailscaleHummingbirdTests runner>'

The --application mode uses a private mount namespace (sudo -n unshare) for the fixture CA trust store.
"""
import json
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import urllib.request

from harness import ROOT, callback, free_port, hash_runner_libraries, option, scenario
import gvisor_reference
from process_observation import run_observed
import scenarios_tailnet
from scenarios_tailnet import go_build_info, sha256
import tailnet_fixture as fixture
import tcp_bridge_capture

ADAPTER = Path(__file__).resolve().parents[1]
# Provenance: the core's scenario modules and this one.
SOURCES = [*scenarios_tailnet.SOURCES, Path(__file__).resolve()]


def check_tcp_bridge(args, error):
    if not 1 <= args.http_samples <= 256:
        error('--http-samples must be in 1...256')
    if (args.http_fast_only or args.perf or args.http_samples != 6) and not args.http_performance:
        error('HTTP diagnostic options require --http-performance')
    if args.application and (args.trace or args.http_performance):
        error('Application lifecycle acceptance is separate from timed diagnostics')
    if args.grpc_runner and not args.application:
        error('--grpc-runner requires --application')
    if args.grpc_runner is not None and not args.grpc_runner.is_file():
        error('--grpc-runner must name the built gRPC test runner')
    if args.runner is None or not args.runner.is_file():
        error('--runner must name the built TailscaleHummingbirdTests runner')


@scenario('tcp-bridge', 'Hummingbird/native TCP bridge (BridgeNativeTests) against a Go HTTP peer, direct and relay',
          replaces='interop-tcp-bridge.py', requires=('docker or sudo -n docker', 'openssl', 'curl',
                                                      'sudo -n unshare (--application)', 'sudo -n perf (--perf)'),
          options=[option('--runner', type=Path, help='the built TailscaleHummingbirdTests runner'),
                   option('--application', action='store_true',
                          help='validate shared example and lifecycle composition; separate from timed workloads'),
                   option('--grpc-runner', type=Path, help='also run the existing shared-node gRPC composition test'),
                   option('--output', type=Path, help='a new or empty directory inside .build'),
                   option('--scenario', action='append', choices=['direct', 'relay'],
                          help='repeatable; default: direct, relay'),
                   option('--trace', action='store_true',
                          help='capture synthetic peer packets and per-iteration echo times; diagnostic only'),
                   option('--http-performance', action='store_true', help='measure streamed HTTP with fast/slow readers'),
                   option('--http-samples', type=int, default=6, help='HTTP samples per reader mode, 1...256'),
                   option('--http-fast-only', action='store_true', help='sustained fast HTTP diagnostic'),
                   option('--perf', action='store_true',
                          help='attach perf to Swift; use request windows for attribution (was --profile)')],
          check=check_tcp_bridge)
def tcp_bridge(run):
    """The callback uses the shared fixture hook; no host TUN, DNS or routing changes."""
    args = run.args
    output = run.output(args.output, 'tcp-bridge-')
    print(f'Bridge artifacts: {output}', flush=True)
    go = run.go()
    env = fixture.go_build_environment()
    env.pop('SWIFT_TAILSCALE_BRIDGE_APPLICATION', None)
    env.pop('SWIFT_TAILSCALE_BRIDGE_GRPC_RUNNER', None)
    run.peer_and_relay(go, output, 'bridge-http', 'bridge-http', env)
    run.live()
    if args.application:
        env['SWIFT_TAILSCALE_BRIDGE_APPLICATION'] = '1'
    if args.grpc_runner:
        env['SWIFT_TAILSCALE_BRIDGE_GRPC_RUNNER'] = str(args.grpc_runner.resolve())
    artifacts = [args.runner.resolve(), output / 'bridge-http', output / 'derper']
    runners = [args.runner.resolve()]
    if args.grpc_runner:
        runners.append(args.grpc_runner.resolve())
        artifacts.append(args.grpc_runner.resolve())
    for runner in runners:
        artifacts += hash_runner_libraries(runner)
    (output / 'provenance.json').write_text(json.dumps({
        'diagnostics': {'application': args.application, 'grpc_composition': args.grpc_runner is not None,
                        'trace': args.trace, 'http_performance': args.http_performance,
                        'process_metrics': args.trace or args.http_performance,
                        'http_samples': args.http_samples, 'http_fast_only': args.http_fast_only,
                        'profile': args.perf},
        # Keyed relative to the core's parent: SOURCES holds the core's scenario modules
        # and this adapter module, which lives outside the core.
        'diagnostic_sources_sha256': {
            os.path.relpath(path, ROOT.parent): sha256(path)
            for path in [*SOURCES, ROOT / 'scripts/tcp_bridge_capture.py',
                         ROOT / 'scripts/process_observation.py',
                         ROOT / 'Validation/Interop/GoConnectivity/cmd/bridge-http/main.go',
                         ROOT / 'Validation/Interop/GoConnectivity/cmd/bridge-http/diagnostics.go',
                         ROOT / 'Validation/Interop/GoConnectivity/cmd/bridge-http/example.go']},
        'sha256': {str(path): sha256(path) for path in artifacts},
        'gvisor_recovery': gvisor_reference.provenance(go),
        'go_build_info': go_build_info(go, output, ['bridge-http', 'derper'], env),
    }, indent=2) + '\n')
    if args.trace or args.http_performance:
        env['SWIFT_TAILSCALE_BRIDGE_METRICS'] = '1'
    if args.trace:
        env['SWIFT_TAILSCALE_BRIDGE_TRACE'] = '1'
    if args.http_performance:
        env['SWIFT_TAILSCALE_BRIDGE_HTTP_PERFORMANCE'] = '1'
        env['SWIFT_TAILSCALE_BRIDGE_HTTP_SAMPLES'] = str(args.http_samples)
    if args.http_fast_only:
        env['SWIFT_TAILSCALE_BRIDGE_HTTP_FAST_ONLY'] = '1'
    if args.perf:
        env['SWIFT_TAILSCALE_BRIDGE_PROFILE'] = '1'
    for name in args.scenario or ['direct', 'relay']:
        environment = scenarios_tailnet.fixture_environment(env, 'tcp-bridge', SWIFT_TAILSCALE_BRIDGE_RUNNER=str(args.runner.resolve()),
                                          SWIFT_TAILSCALE_BRIDGE_OUTPUT=str(output),
                                          SWIFT_TAILSCALE_BRIDGE_SCENARIO=name,
                                          SWIFT_TAILSCALE_CORE_API_RELAY_PORT=str(free_port()))
        with (output / f'{name}-fixture.log').open('w') as log:
            fixture.run_control_map(environment, log)
        result = output / f'{name}-result.json'
        skipped = output / f'{name}-skipped.json'
        print((result if result.exists() else skipped).read_text(), flush=True)


def bridge_trusted_command(work, name, command, env):
    # The ordinary NodeService client trusts the fixture CA through the
    # public examples' private trust-store mount.
    keys = {'PATH', 'HOME', 'USER', 'LANG', 'LD_LIBRARY_PATH', 'GOMAXPROCS',
            'ASAN_OPTIONS', 'TSAN_OPTIONS', 'SSL_CERT_FILE'}
    environment = {key: value for key, value in env.items() if key in keys or key.startswith('SWIFT_TAILSCALE_BRIDGE_')}
    return fixture.linux_trust_command(work / f'bridge-trust-{name}.json', work / 'ca.pem', command, environment)


@callback('tcp-bridge')
def tcp_bridge_fixture(fixture_path, control_port):
    work = fixture.fixture_directory(fixture_path)
    output = Path(os.environ['SWIFT_TAILSCALE_BRIDGE_OUTPUT'])
    name = os.environ['SWIFT_TAILSCALE_BRIDGE_SCENARIO']
    port = os.environ['SWIFT_TAILSCALE_CORE_API_RELAY_PORT']
    control = f'https://localhost:{control_port}/'
    run_dir = work / 'bridge'
    run_dir.mkdir()
    fixture.install_relay_certificate(work)
    env = fixture.relay_environment(work, name, SWIFT_TAILSCALE_HTTP_ASSETS=str(
        ADAPTER / 'Validation/HummingbirdHello/Sources/Hello/www'))
    processes = []
    try:
        with (output / f'{name}-derper.log').open('w') as relay_log, (output / f'{name}-go.log').open('w') as go_log:
            relay = subprocess.Popen(fixture.derper_command(output / 'derper', f'127.0.0.1:{port}', work,
                                                            run_dir / 'derper.json'),
                                     env=env, stdout=relay_log, stderr=relay_log)
            processes.append(relay)
            peer = subprocess.Popen([str(output / 'bridge-http'), str(run_dir), control, str(work / 'auth.key'), name],
                                    env=env, stdout=go_log, stderr=go_log)
            processes.append(peer)
            fixture.wait_for(lambda: (run_dir / 'go-ready').exists(), processes)
            env.update(SWIFT_TAILSCALE_BRIDGE_DIR=str(run_dir), SWIFT_TAILSCALE_BRIDGE_CONTROL=control,
                       SWIFT_TAILSCALE_BRIDGE_CA=str(work / 'ca.pem'), SWIFT_TAILSCALE_BRIDGE_AUTH=str(work / 'auth.key'),
                       SWIFT_TAILSCALE_BRIDGE_TLS_CERT=str(work / 'server.pem'),
                       SWIFT_TAILSCALE_BRIDGE_TLS_KEY=str(work / 'server.key'))
            with (output / f'{name}-swift.log').open('w') as swift_log:
                command = [os.environ['SWIFT_TAILSCALE_BRIDGE_RUNNER'], '--testing-library', 'swift-testing',
                           '--filter', 'BridgeNativeTests', '--no-parallel']
                if env.get('SWIFT_TAILSCALE_BRIDGE_APPLICATION') == '1':
                    command = bridge_trusted_command(work, 'http', command, env)
                if env.get('SWIFT_TAILSCALE_BRIDGE_METRICS') == '1':
                    run_observed(command, env, swift_log, output / f'{name}-process.json')
                else:
                    subprocess.run(command, env=env, stdout=swift_log, stderr=swift_log, check=True, timeout=175)
            report = (output / f'{name}-swift.log').read_text()
            if continuation_skip(report, name):
                (output / f'{name}-skipped.json').write_text(json.dumps({
                    'path': name, 'status': 'skipped', 'accepted': False,
                    'reason': 'swiftlang/swift#93179: live relay continuation-runtime exception',
                }, indent=2) + '\n')
                return
            peer.wait(timeout=10)
            if peer.returncode:
                raise RuntimeError(f'Go bridge peer exited {peer.returncode}')
            if grpc_runner := env.get('SWIFT_TAILSCALE_BRIDGE_GRPC_RUNNER'):
                with (output / f'{name}-grpc.log').open('w') as grpc_log:
                    subprocess.run(bridge_trusted_command(work, 'grpc', [
                        grpc_runner, '--testing-library', 'swift-testing', '--filter', 'OwnershipTests/sharedNode',
                        '--no-parallel'], env), env=env, stdout=grpc_log, stderr=grpc_log, check=True, timeout=120)
                grpc_report = (output / f'{name}-grpc.log').read_text()
                if 'with 1 test ' not in grpc_report or 'passed' not in grpc_report:
                    raise RuntimeError('expected one selected gRPC shared-node test')
                if 'skipped' in grpc_report:
                    if not grpc_provider_skip(grpc_report):
                        raise RuntimeError('unexpected gRPC execution skip')
                    grpc_result = {'status': 'skipped', 'accepted': False, 'reason': 'existing gRPC provider TSan exception'}
                else:
                    grpc_result = json.loads((run_dir / 'swift-grpc-composition.json').read_text())
                    if grpc_result != {'shared_clients': True, 'joined_server_shutdown': True, 'joined_node_shutdown': True}:
                        raise RuntimeError(f'incomplete gRPC composition: {grpc_result}')
                (output / f'{name}-grpc-result.json').write_text(json.dumps(grpc_result, indent=2) + '\n')
            if env.get('SWIFT_TAILSCALE_BRIDGE_METRICS') == '1':
                context = ssl.create_default_context(cafile=str(work / 'ca.pem'))
                opener = urllib.request.build_opener(urllib.request.ProxyHandler({}),
                                                     urllib.request.HTTPSHandler(context=context))
                with opener.open(f'https://localhost:{port}/debug/vars', timeout=5) as response:
                    metrics = json.load(response)
                with opener.open(f'https://localhost:{port}/debug/varz', timeout=5) as response:
                    prometheus = response.read().decode('utf-8')
                drops = [line for line in prometheus.splitlines()
                         if line.startswith(('derp_packets_dropped', 'derp_bytes_dropped'))]
                if not drops:
                    raise RuntimeError('relay drop metrics selection is empty')
                (output / f'{name}-relay-drops.txt').write_text('\n'.join(drops) + '\n')
                (output / f'{name}-relay-metrics.json').write_text(
                    json.dumps({key: value for key, value in metrics.items()
                                if key == 'derp' or key.startswith('derp_')}, indent=2) + '\n')
        report = (output / f'{name}-swift.log').read_text()
        if not bridge_test_passed(report):
            raise RuntimeError('expected exactly one enabled passing bridge test')
        result = json.loads((run_dir / 'go-result.json').read_text())
        if env.get('SWIFT_TAILSCALE_BRIDGE_APPLICATION') == '1':
            composition = json.loads((run_dir / 'swift-composition.json').read_text())
            if result.get('example_parity') is not True:
                raise RuntimeError('incomplete HTTP example parity')
            if composition != {'shared_clients': True, 'joined_node_shutdown': True} and not http_composition_skip(
                    composition, report):
                raise RuntimeError(f'incomplete HTTP example/lifecycle composition: {composition}')
            result['composition'] = composition
        if result['path'] != name or result['families'] != 2:
            raise RuntimeError(f'wrong path/family proof: {result}')
        for key in ['route', 'half_close', 'slow_reader', 'abort_recovery', 'configured_tls']:
            if result[key] is not True:
                raise RuntimeError(f'missing {key} acceptance')
        if env.get('SWIFT_TAILSCALE_BRIDGE_TRACE') == '1':
            summary = tcp_bridge_capture.summarize(run_dir / 'packets.pcap', result)
            summary['capture_stop'] = json.loads((run_dir / 'capture-stop.json').read_text())
            (output / f'{name}-capture-summary.json').write_text(json.dumps(summary, indent=2) + '\n')
        (output / f'{name}-result.json').write_text(json.dumps(result, indent=2) + '\n')
        print(json.dumps(result), flush=True)
    finally:
        for process in reversed(processes):
            fixture.stop(process)
        # Payload completion is not acceptance when Swift cleanup fails. Keep
        # the peer's evidence under an explicitly unaccepted name in that case.
        peer_result = run_dir / 'go-result.json'
        if peer_result.is_file() and not (output / f'{name}-result.json').exists():
            shutil.copyfile(peer_result, output / f'{name}-unaccepted-result.json')
        if (run_dir / 'packets.pcap').exists():
            shutil.copyfile(run_dir / 'packets.pcap', output / f'{name}-packets.pcap')
        if (run_dir / 'capture-stop.json').exists():
            shutil.copyfile(run_dir / 'capture-stop.json', output / f'{name}-capture-stop.json')
        shutil.rmtree(run_dir / 'go-state', ignore_errors=True)
        for config in work.glob('bridge-trust-*.json'):
            config.unlink()
        for secret in [work / 'localhost.key', run_dir / 'derper.json']:
            secret.unlink(missing_ok=True)


def continuation_skip(report, scenario):
    """Only the test-local, version-gated relay exception is an accepted skip."""
    return (scenario == 'relay' and 'with 1 test ' in report and 'skipped' in report
            and 'swiftlang/swift#93179: live relay continuation-runtime exception' in report
            and 'WARNING: ThreadSanitizer' not in report and '✘' not in report)


def bridge_test_passed(report):
    """A subscenario marker must not hide a skipped test or sanitizer failure."""
    return ('with 1 test ' in report and 'passed' in report
            and not any('Test ' in line and ' skipped' in line for line in report.splitlines())
            and 'WARNING: ThreadSanitizer' not in report and '✘' not in report)


def http_composition_skip(composition, report):
    """Recognize only the explicitly recorded live shared-client subscenario."""
    reason = 'Linux arm64 Swift 6.4.1-6.4.3 proxy Mutex TSan report'
    return (composition == {'status': 'skipped', 'accepted': False, 'reason': reason}
            and 'Shared HTTP clients skipped: ' + reason in report
            and 'WARNING: ThreadSanitizer' not in report and '✘' not in report)


def grpc_provider_skip(report):
    """Recognize only the existing shared-node definition's provider exception."""
    return ('with 1 test ' in report and 'skipped' in report
            and 'Independent gRPC clients share a running node and event-loop group' in report
            and 'gRPC provider state TSan reports on Linux arm64 Swift 6.4.1-6.4.3' in report
            and 'WARNING: ThreadSanitizer' not in report and '✘' not in report)
