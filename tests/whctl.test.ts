import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test, type TestContext } from 'node:test'
import { fileURLToPath } from 'node:url'

const script = fileURLToPath(new URL('../whctl.sh', import.meta.url))

function shell(strings: TemplateStringsArray, ...values: string[]) {
  return String.raw(strings, ...values).replaceAll('\\$', '$')
}

function fixture(t: TestContext) {
  const root = mkdtempSync(join(tmpdir(), 'whctl-test-'))
  t.after(() => rmSync(root, { recursive: true, force: true }))
  const bin = join(root, 'bin')
  const configs = join(root, 'algokit configs')
  const log = join(root, 'commands')
  mkdirSync(bin)
  mkdirSync(configs)
  writeFileSync(log, '')

  function mock(name: string, body: string) {
    writeFileSync(join(bin, name), '#!/bin/bash\n' +
      'printf "%s %s\\n" "${0##*/}" "$*" >> "$MOCK_LOG"\n' + body + '\n', { mode: 0o700 })
  }

  function chain(name: string, config: object = {
    name: `test_${name}`,
    services: { algod: { ports: [{ target: 8080, protocol: 'tcp', host_ip: '127.0.0.1' }] } },
  }) {
    const dir = join(configs, `sandbox_${name}`)
    mkdirSync(dir)
    writeFileSync(join(dir, 'compose.yml'), JSON.stringify(config))
    return dir
  }

  function run(args: string[], env: NodeJS.ProcessEnv = {}, entry = script, answer?: string) {
    const interactive = answer !== undefined
    const command = [entry, ...args].map(value => "'" + value.replaceAll("'", "'\\''") + "'").join(' ')
    const result = spawnSync(interactive ? 'script' : entry, interactive ? ['-qec', command, '/dev/null'] : args, {
      cwd: root,
      encoding: 'utf8',
      input: answer,
      timeout: 15_000,
      env: {
        PATH: `${bin}:/usr/bin:/bin`,
        HOME: root,
        WHCTL_PROFILE: 'test-profile',
        WHCTL_NAMESPACE: 'test-namespace',
        WHCTL_ALGOKIT_HOME: configs,
        WHCTL_STATE: join(root, 'state'),
        WHCTL_SHARED_NETWORK: '',
        MOCK_LOG: log,
        ...env,
      },
    })
    assert.ifError(result.error)
    return { code: result.status, output: result.stdout + result.stderr }
  }

  return {
    root, mock, chain, run,
    calls: () => readFileSync(log, 'utf8'),
    composeInput: () => JSON.parse(readFileSync(log + '.compose-input', 'utf8')),
  }
}

function dockerMock(f: ReturnType<typeof fixture>) {
  f.mock('docker', shell`
case "$1" in
  info) if [[ "$DRAIN_STDIN" == yes ]]; then cat >/dev/null; fi; exit 0;;
  ps) exit "\${IDENTITY_EXIT:-0}";;
  network)
    case "$2" in
      ls) exit 0;;
      inspect)
        if [[ "\${@: -1}" == "$MISSING_NETWORK" && ! -f "$MOCK_LOG.created" ]]; then exit 1; fi
        if [[ "$3" == --format ]]; then printf '%s %s\n' "\${@: -1}" "\${DRIVER:-bridge}"
        else printf '[{"IPAM":{"Config":[{"Subnet":"172.20.0.0/16","Gateway":"172.20.0.1"}]},"Containers":{"peer":{"IPv4Address":"172.20.0.2/16"}}}]\n'; fi;;
      create) touch "$MOCK_LOG.created";;
      disconnect)
        [[ -z "$DISCONNECT_EXIT" ]] || exit "$DISCONNECT_EXIT"
        rm -f "$MOCK_LOG.shared.$3.$4";;
      connect)
        [[ -z "$CONNECT_EXIT" ]] || exit "$CONNECT_EXIT"
        [[ "$FAIL_CONTAINER" != "\${@: -1}" ]] || exit 1
        printf '%s\n' "$6" > "$MOCK_LOG.shared.$7.$8";;
      *) exit 90;;
    esac;;
  inspect)
    case "$*" in
      *'name.minikube.sigs.k8s.io'*) printf 'test-profile\ndevnet-test\n';;
      *'{{json .NetworkSettings.Networks}}'*) printf '%s\n' "$NETWORKS" | sed 's/^$/{}/';;
      *'range .Aliases'*)
        bridge=$(cut -d '"' -f 2 <<< "$5")
        if [[ "$ALREADY_CONNECTED" == "$6" ]]; then
          printf 'attached\n%s\n' "$ALIASES"
        elif [[ -f "$MOCK_LOG.shared.$bridge.$6" ]]; then
          printf 'attached\n'
          cat "$MOCK_LOG.shared.$bridge.$6"
        fi;;
      *'{{.IPAddress}}'*) printf '172.20.0.3\n';;
      *) exit 90;;
    esac;;
  volume) [[ "$2" == ls ]] && exit 0;;
  compose)
    shift
    [[ "$1" != version ]] || exit 0
    shift 2
    file="$2"
    shift 2
    [[ "$1" != -p ]] || shift 2
    case "$*" in
      'config --format json') if [[ -n "$GENERATED_CONFIG" ]]; then echo "$GENERATED_CONFIG"; else cat "$file"; fi;;
      'config --services') printf 'algod\n';;
      'ps -a') printf 'algod test container\n';;
      'ps -a --services')
        printf '%s\n' "\${PRESENT-algod}" | sed '/^$/d'
        exit "\${PS_EXIT:-0}";;
      'ps --status running --services')
        printf '%s\n' "\${RUNNING-algod}" | sed '/^$/d';;
      'ps -a -q indexer') printf 'cd1234567890\n';;
      'ps -a -q algod') printf 'ab1234567890\n';;
      'port algod 8080') printf '%s\n' "\${ENDPOINT:-127.0.0.1:32101}";;
      'port algod 7833') printf '127.0.0.1:32102\n';;
      'port indexer 8980'|'port algod 8980') printf '127.0.0.1:32103\n';;
      'exec -T algod curl '*'/versions') echo '{"genesis_hash_b64":"unique"}';;
      'exec -T algod curl '*'/health'|'exec -T algod curl '*'/v1/wallets') exit 0;;
      'exec -T algod goal node status') cat >/dev/null;;
      'up -d --no-recreate')
        if [[ "$file" == - ]]; then cat > "$MOCK_LOG.compose-input"; fi;;
      start|stop|restart|'down --volumes --remove-orphans') exit 0;;
      *) exit 90;;
    esac;;
  *) exit 90;;
esac`)
}

test('CLI rejects invalid arguments before contacting services', t => {
  const f = fixture(t)
  assert.equal(f.run(['help']).code, 0)
  for (const args of [
    ['status', 'extra'], ['start', 'extra'], ['health', 'extra'], ['verify-network', 'extra'], ['chain', 'create', '../other'],
    ['create', 'algorand', 'alpha', '--network'], ['share', '--all', '--network', 'foo'],
    ['create', 'algorand', 'alpha', '--network', 'host'], ['share', 'alpha', '--network', '../bad'],
    ['create', 'algorand', 'alpha', '--network', 'a', '--network', 'b'],
    ['create', 'algorand', 'alpha', '--no-start', '--wait'],
    ['chain', 'create', 'alpha', '--wait', '--no-start'],
    ['create', 'algorand', 'alpha', '--wait', '--wait'],
    ['stop', 'algorand', 'alpha', '--wait'], ['start', 'algorand', '--wait'],
    ['chain', 'start', '--all', '--wait'], ['restart', 'algorand', 'alpha', '--wait', '--wait'],
    ['delete', 'all'], ['devnet-down'], ['chain', 'reset', 'alpha'],
  ]) {
    assert.equal(f.run(args).code, 2, args.join(' '))
  }
  assert.equal(f.run(['version'], { WHCTL_PROFILE: 'invalid/name' }).code, 2)
  assert.equal(f.calls(), '')
})

test('bare invocation shows a quick start and help lists all commands by topic', t => {
  const f = fixture(t)
  const quick = f.run([])
  assert.equal(quick.code, 0, quick.output)
  assert.match(quick.output, /create algorand dev/)
  assert.doesNotMatch(quick.output, /devnet-down|diagnostics|chain partkeys/)
  assert.ok(quick.output.trim().split('\n').length <= 12)
  assert.match(f.run(['help', 'wormhole']).output, /remove wormhole/)
  assert.match(f.run(['help', 'algorand']).output, /wait algorand NAME/)
  assert.match(quick.output, /networking/)
  const networking = f.run(['help', 'networking'])
  assert.equal(networking.code, 0, networking.output)
  assert.match(networking.output, /^NETWORKING$/m)
  assert.match(networking.output, /^  network +/m)
  assert.match(networking.output, /^  ports \[NAME\]/m)
  assert.match(networking.output, /^  share \[NAME\|--all\]/m)
  assert.match(networking.output, /^  share NAME --network NETWORK/m)
  const troubleshooting = f.run(['help', 'troubleshoot']).output
  assert.match(troubleshooting, /diagnostics/)
  assert.doesNotMatch(troubleshooting, /^  (network|ports|share) /m)
  assert.deepEqual(f.run(['help', 'quick']), quick)
  const full = f.run(['help'])
  assert.equal(full.code, 0, full.output)
  assert.equal(f.run(['help', 'all']).code, 2)
  for (const args of [['--help'], ['-h']]) {
    assert.deepEqual(f.run(args), full)
  }
  for (const command of ['dashboard', 'describe', 'verify-network', 'chain preflight', 'chain partkeys', 'watch']) {
    assert.ok(full.output.includes(command), command)
  }
  assert.match(full.output, /WORMHOLE[\s\S]*ALGORAND[\s\S]*NETWORKING[\s\S]*TROUBLESHOOTING/)
})

test('a copy of whctl.sh runs and installs from a directory with no companion files', t => {
  const f = fixture(t)
  const dir = join(f.root, 'standalone copy')
  mkdirSync(dir)
  const copy = join(dir, 'whctl')
  copyFileSync(script, copy)
  const help = f.run(['help'], {}, copy)
  assert.equal(help.code, 0, help.output)
  assert.deepEqual(help, f.run(['help']))

  const installed = join(f.root, '.local', 'bin', 'whctl')
  const result = f.run(['install'], {}, copy)
  assert.equal(result.code, 0, result.output)
  assert.deepEqual(readFileSync(installed), readFileSync(copy))
  assert.deepEqual(f.run(['version'], {}, installed), f.run(['version']))
})

test('failed Docker identity lookup blocks a chain mutation', t => {
  const f = fixture(t)
  f.chain('alpha')
  dockerMock(f)
  assert.equal(f.run(['chain', 'start', 'alpha'], { IDENTITY_EXIT: '1' }).code, 1)
  assert.doesNotMatch(f.calls(), / up -d| start$/m)
})

test('service sets must match before a chain is considered running or stopped', t => {
  const f = fixture(t)
  f.chain('alpha')
  dockerMock(f)
  for (const running of ['orphan', '']) {
    const result = f.run(['chain', 'start', 'alpha'], { PRESENT: 'orphan', RUNNING: running })
    assert.match(result.output, /state is 'partial'/)
    assert.equal(result.code, 3)
  }
  assert.equal(f.run(['chain', 'start', 'alpha'], { PS_EXIT: '1' }).code, 1)
  assert.doesNotMatch(f.calls(), / up -d| start$/m)
})

test('existing containers are started without recreation', t => {
  const f = fixture(t)
  f.chain('alpha')
  dockerMock(f)
  assert.equal(f.run(['chain', 'start', 'alpha'], { RUNNING: '' }).code, 0)
  assert.match(f.calls(), / -p test_alpha start$/m)
  assert.doesNotMatch(f.calls(), / up -d/)
})

test('lifecycle commands accept a scope and keep the legacy --all option', t => {
  const f = fixture(t)
  f.chain('alpha')
  dockerMock(f)
  f.mock('minikube', 'exit 0')
  f.mock('kubectl', 'printf "statefulset.apps/guardian"')
  const stopped = { RUNNING: '' }
  for (const action of ['start', 'stop', 'restart']) {
    const result = f.run([action, 'algorand'], action === 'stop' ? {} : stopped)
    assert.equal(result.code, 0, result.output)
  }
  assert.doesNotMatch(f.calls(), /^minikube |^kubectl /m)
  assert.match(f.calls(), /-p test_alpha start$/m)
  assert.match(f.calls(), /-p test_alpha stop$/m)
  const named = f.run(['start', 'all'])
  const legacy = f.run(['start', '--all'])
  assert.equal(named.code, 0, named.output)
  assert.deepEqual(legacy, named)
})

test('status and health can target either environment independently', t => {
  const f = fixture(t)
  f.chain('alpha')
  dockerMock(f)
  f.mock('minikube', 'exit 1')
  const algoStatus = f.run(['status', 'algorand'])
  assert.equal(algoStatus.code, 0, algoStatus.output)
  assert.match(algoStatus.output, /alpha\s+running/)
  assert.doesNotMatch(algoStatus.output, /Wormhole Minikube/)
  const stopped = { RUNNING: '' }
  assert.equal(f.run(['health', 'algorand'], stopped).code, 0)
  assert.equal(f.run(['health', 'algorand', '--strict'], stopped).code, 1)
  assert.doesNotMatch(f.calls(), /^minikube /m)

  const before = f.calls().length
  const wormholeStatus = f.run(['status', 'wormhole'])
  assert.equal(wormholeStatus.code, 0, wormholeStatus.output)
  assert.doesNotMatch(wormholeStatus.output, /AlgoKit/)
  assert.equal(f.run(['health', 'wormhole']).code, 1)
  assert.doesNotMatch(f.calls().slice(before), /^docker /m)
  assert.equal(f.run(['health', 'all'], stopped).code, 1)
})

test('shared verbs can target a specific Algorand chain', t => {
  const f = fixture(t)
  f.chain('alpha')
  const beta = f.chain('beta')
  dockerMock(f)
  const stopped = { RUNNING: '' }
  assert.equal(f.run(['create', 'wormhole', 'alpha']).code, 2)
  assert.equal(f.run(['start', 'algorand', 'alpha'], stopped).code, 0)
  assert.equal(f.run(['restart', 'algorand', 'alpha']).code, 0)
  assert.equal(f.run(['stop', 'algorand', 'alpha']).code, 0)
  const result = f.run(['status', 'algorand', 'alpha'])
  assert.equal(result.code, 0, result.output)
  assert.match(result.output, /AlgoKit alpha \/ project test_alpha/)
  assert.equal(f.run(['health', 'algorand', 'alpha'], stopped).code, 1)
  assert.equal(f.run(['remove', 'algorand', 'alpha']).code, 2)
  assert.equal(f.run(['remove', 'algorand', 'alpha', '--yes']).code, 0)
  assert.doesNotThrow(() => readFileSync(join(beta, 'compose.yml')))
  assert.doesNotMatch(f.calls(), / -p test_beta |^minikube /m)
})

test('version reports the network management release', t => {
  const f = fixture(t)
  for (const flag of ['version', '--version']) {
    assert.deepEqual(f.run([flag]), { code: 0, output: '1.1.0\n' })
  }
})

test('Algorand status shows saved and default bridges without changing Docker', t => {
  const f = fixture(t)
  const dir = f.chain('alpha')
  f.chain('beta')
  f.chain('gamma')
  dockerMock(f)
  writeFileSync(join(dir, '.whctl-network'), 'Team_net.1\n')
  const env = { WHCTL_SHARED_NETWORK: 'fallback' }
  const list = f.run(['status', 'algorand'], env)
  assert.equal(list.code, 0, list.output)
  assert.match(list.output, /ALGOD_RPC\s+DOCKER_NETWORK\s+COMPOSE_DIR/)
  assert.match(list.output, /alpha\s+running\s+\S+\s+Team_net\.1\s/)
  assert.match(list.output, /beta\s+running\s+\S+\s+devnet-test\s/)
  assert.match(list.output, /gamma\s+running\s+\S+\s+devnet-test\s/)
  const one = f.run(['status', 'algorand', 'alpha'], { ...env, RUNNING: '' })
  assert.match(one.output, /Configured Docker network: Team_net\.1/)
  assert.equal(f.calls().match(/name\.minikube\.sigs\.k8s\.io/g)?.length, 1)
  const disabled = f.run(['status', 'algorand'])
  assert.match(disabled.output, /Team_net\.1 \(disabled\)/)
  assert.match(disabled.output, /beta\s+running\s+\S+\s+\(disabled\)/)
  assert.doesNotMatch(f.calls(), /^docker network | (up|start|restart|stop|down)\b/m)
})

test('sharing requires an exact alias on an existing attachment and preserves manual settings', t => {
  const f = fixture(t)
  const dir = f.chain('alpha')
  dockerMock(f)
  const saved = join(dir, '.whctl-network')
  writeFileSync(saved, 'original\n')
  const args = ['share', 'alpha', '--network', 'manual']
  const env = { ALREADY_CONNECTED: 'ab1234567890' }
  for (const aliases of ['', 'alpha-algod-other\nother-alpha-algod']) {
    const result = f.run(args, { ...env, ALIASES: aliases })
    assert.equal(result.code, 1, result.output)
    assert.match(result.output, /'manual' without DNS alias 'alpha-algod'/)
    assert.doesNotMatch(result.output, /from Docker:/)
    assert.equal(readFileSync(saved, 'utf8'), 'original\n')
  }
  const valid = f.run(args, { ...env, ALIASES: 'other\nalpha-algod\nlast' })
  assert.equal(valid.code, 0, valid.output)
  assert.match(valid.output, /http:\/\/alpha-algod:8080/)
  assert.doesNotMatch(f.calls(), /^docker network (connect|disconnect) /m)
})

test('chain start attaches its RPC container and prints Codex and pod endpoints', t => {
  const f = fixture(t)
  f.chain('alpha')
  dockerMock(f)
  const env = { WHCTL_SHARED_NETWORK: 'devnet-test' }
  const first = f.run(['chain', 'start', 'alpha'], env)
  assert.equal(first.code, 0, first.output)
  assert.match(first.output, /docker run --network devnet-test CODEX_IMAGE/)
  assert.match(first.output, /http:\/\/alpha-algod:8080/)
  assert.match(first.output, /http:\/\/172\.20\.0\.3:8080/)
  assert.match(f.calls(), /docker network connect --gw-priority -1 --alias alpha-algod devnet-test ab1234567890/)
  assert.equal(f.run(['share', 'alpha'], env).code, 0)
  assert.equal(f.calls().match(/^docker network connect /gm)?.length, 1)
})

test('create saves a new Docker bridge before deferred startup and reuses it', t => {
  const f = fixture(t)
  dockerMock(f)
  f.mock('algokit', 'exit 0')
  const core = join(f.root, 'algokit/core')
  mkdirSync(core, { recursive: true })
  writeFileSync(join(core, 'sandbox.py'), `
def get_docker_compose_yml(name):
    return "name: " + name + "\\nports:\\n" + "".join(f"- {p}:{p}\\n" for p in [8080,7833,8980,9392])
def get_algod_network_template(): return '{"NetworkName":"test"}'
def get_conduit_yaml(): return ""
def get_config_json(): return "{}"
`)
  const env = {
    PYTHONPATH: f.root, MISSING_NETWORK: 'Team_net.1', WHCTL_SHARED_NETWORK: 'devnet-test',
    GENERATED_CONFIG: JSON.stringify({ name: 'algokit_sandbox_alpha',
      services: { algod: { ports: [{ target: 8080, host_ip: '127.0.0.1' }] } } }),
  }
  const result = f.run(['create', 'algorand', 'alpha', '--no-start', '--network', 'Team_net.1'], env)
  assert.equal(result.code, 0, result.output)
  assert.match(f.calls(), /^docker network create --driver bridge Team_net\.1$/m)
  assert.doesNotMatch(f.calls(), /network connect|up -d/)
  const start = f.run(['start', 'algorand', 'alpha'], env)
  assert.equal(start.code, 0, start.output)
  assert.match(f.calls(), /--alias alpha-algod Team_net\.1 ab1234567890/)
  assert.equal(f.calls().match(/^docker network create /gm)?.length, 1)
  assert.doesNotMatch(f.calls(), /name.minikube/)
  assert.doesNotMatch(f.calls(), /goal node status/)

  // The mock returns one generated project per fixture.
  const second = fixture(t)
  dockerMock(second)
  second.mock('algokit', 'exit 0')
  const ready = second.run(['create', 'algorand', 'beta', '--network', 'beta-net', '--wait'], {
    ...env, WHCTL_CONTAINER: '1',
    GENERATED_CONFIG: JSON.stringify({ name: 'algokit_sandbox_beta',
      services: { algod: { ports: [8080, 7833, 8980].map(target => ({ target, host_ip: '127.0.0.1' })) } } }),
  })
  assert.equal(ready.code, 0, ready.output)
  assert.match(ready.output, /Shared Docker network: beta-net[\s\S]*AlgoKit beta: healthy/)
})

test('switching bridges preserves other attachments and waits for a successful connect', t => {
  const f = fixture(t)
  f.chain('alpha', {
    name: 'test_alpha', networks: { default: { name: 'test_alpha_default' } },
    services: { algod: { ports: [{ target: 8080 }, { target: 7833 }] } },
  })
  dockerMock(f)
  const endpoint = { Aliases: ['alpha-algod'], GwPriority: -1 }
  const env = { NETWORKS: JSON.stringify({
    old: endpoint, test_alpha_default: endpoint, unrelated: { GwPriority: -1 },
  }), WHCTL_SHARED_NETWORK: 'devnet-test' }
  const args = ['share', 'alpha', '--network', 'existing']
  assert.equal(f.run(args, { ...env, IDENTITY_EXIT: '1' }).code, 1)
  assert.doesNotMatch(f.calls(), /^docker network /m)
  assert.equal(f.run(args, { ...env, DRIVER: 'overlay' }).code, 1)
  assert.doesNotMatch(f.calls(), /^docker network connect /m)
  assert.equal(f.run(args, { ...env, CONNECT_EXIT: '1' }).code, 1)
  assert.doesNotMatch(f.calls(), /^docker network disconnect /m)
  const result = f.run(args, env)
  assert.equal(result.code, 0, result.output)
  assert.match(f.calls(), /--alias alpha-algod existing ab1234567890/)
  assert.deepEqual(f.calls().match(/^docker network disconnect .*$/gm), ['docker network disconnect old ab1234567890'])
  assert.doesNotMatch(f.calls(), /network (create|rm)|name.minikube/)
  const restart = f.run(['restart', 'algorand', 'alpha'], { WHCTL_SHARED_NETWORK: 'devnet-test' })
  assert.equal(restart.code, 0, restart.output)
  assert.match(restart.output, /Shared Docker network: existing/)
})

test('an incomplete network switch rolls back only the new connections', t => {
  const f = fixture(t)
  const dir = f.chain('alpha', {
    name: 'test_alpha',
    services: { algod: { ports: [{ target: 8080 }] }, indexer: { ports: [{ target: 8980 }] } },
  })
  dockerMock(f)
  const saved = join(dir, '.whctl-network')
  writeFileSync(saved, 'original\n')
  const args = ['share', 'alpha', '--network', 'replacement']
  const env = { FAIL_CONTAINER: 'cd1234567890', NETWORKS: JSON.stringify({
    original: { Aliases: ['alpha-algod'], GwPriority: -1 },
  }) }
  const failed = f.run(args, env)
  assert.equal(failed.code, 1)
  assert.doesNotMatch(failed.output, /from Docker:/)
  assert.match(f.calls(), /--alias alpha-indexer replacement cd1234567890/)
  assert.equal(readFileSync(saved, 'utf8'), 'original\n')
  assert.equal(f.run(args, { ...env, ALREADY_CONNECTED: 'ab1234567890', ALIASES: 'alpha-algod' }).code, 1)
  assert.deepEqual(f.calls().match(/^docker network disconnect .*$/gm), [
    'docker network disconnect replacement ab1234567890',
  ])
})

test('a failed save undoes the new connection and preserves the old bridge', t => {
  const f = fixture(t)
  const dir = f.chain('alpha')
  dockerMock(f)
  f.mock('mv', 'exit 1')
  writeFileSync(join(dir, '.whctl-network'), 'original\n')
  const result = f.run(['share', 'alpha', '--network', 'newbridge'], {
    NETWORKS: JSON.stringify({ original: { Aliases: ['alpha-algod'], GwPriority: -1 } }),
  })
  assert.equal(result.code, 1)
  assert.match(f.calls(), /network disconnect newbridge ab1234567890/)
  assert.doesNotMatch(f.calls(), /network disconnect original/)
  assert.equal(readFileSync(join(dir, '.whctl-network'), 'utf8'), 'original\n')
})

test('failed cleanup keeps the new setting and retries without reconnecting', t => {
  const f = fixture(t)
  const dir = f.chain('alpha')
  dockerMock(f)
  const args = ['share', 'alpha', '--network', 'replacement']
  const env = { NETWORKS: JSON.stringify({
    original: { Aliases: ['alpha-algod'], GwPriority: -1 },
  }) }
  const failed = f.run(args, { ...env, DISCONNECT_EXIT: '1' })
  assert.equal(failed.code, 1)
  assert.match(failed.output, /Retry 'whctl share alpha --network replacement'/)
  assert.equal(readFileSync(join(dir, '.whctl-network'), 'utf8'), 'replacement\n')
  assert.equal(f.run(args, env).code, 0)
  assert.equal(f.calls().match(/^docker network connect /gm)?.length, 1)
  assert.equal(f.calls().match(/^docker network disconnect original /gm)?.length, 2)
  assert.doesNotMatch(f.calls(), /network disconnect replacement/)
})

test('automatic sharing rejects symlinked network settings', t => {
  const f = fixture(t)
  const dir = f.chain('alpha')
  dockerMock(f)
  const other = join(f.root, 'other')
  writeFileSync(other, 'unexpected\n')
  symlinkSync(other, join(dir, '.whctl-network'))
  const result = f.run(['share', 'alpha'], { WHCTL_SHARED_NETWORK: 'devnet-test' })
  assert.equal(result.code, 1)
  assert.match(result.output, /Unsafe Docker network setting/)
  assert.doesNotMatch(f.calls(), /^docker network /m)
})

test('a stopped chain switches on its next start', t => {
  const f = fixture(t)
  f.chain('alpha')
  dockerMock(f)
  const result = f.run(['share', 'alpha', '--network', 'later'], { RUNNING: '' })
  assert.equal(result.code, 0, result.output)
  assert.doesNotMatch(f.calls(), /network (connect|disconnect)/)
  assert.equal(f.run(['start', 'algorand', 'alpha'], { RUNNING: '', WHCTL_SHARED_NETWORK: 'devnet-test' }).code, 0)
  assert.match(f.calls(), /--alias alpha-algod later ab1234567890/)
})

test('Wormhole setup publishes shared endpoints in the configured namespace', t => {
  const f = fixture(t)
  dockerMock(f)
  f.mock('minikube', 'exit 0')
  f.mock('kubectl', shell`
case "$*" in
  *'get statefulset/guardian'*) printf 'statefulset.apps/guardian';;
  *'get namespace test-namespace'*) printf 'namespace/test-namespace';;
  *'get service whctl-share-'*)
    if [[ "$COLLISION" == true ]]; then printf 'whctl-share-algorand|'; fi;;
  *'apply -f -'*) cat >> "$MOCK_LOG";;
  *) exit 90;;
esac`)
  const env = { WHCTL_SHARED_NETWORK: 'devnet-test' }
  const result = f.run(['start'], env)
  assert.equal(result.code, 0, result.output)
  assert.match(result.output, /Wormhole EVM RPC: http:\/\/test-profile:31545/)
  assert.match(result.output, /docker network connect devnet-test CONTAINER_NAME/)
  assert.match(f.calls(), /kubectl --context=test-profile -n test-namespace apply -f -/)
  assert.match(f.calls(), /"type": "NodePort".*"nodePort": 31401/)
  assert.doesNotMatch(f.calls(), /^docker network connect /m)
  const collision = f.run(['start'], { ...env, COLLISION: 'true' })
  assert.equal(collision.code, 1)
  assert.match(collision.output, /already exists and is managed separately/)
  assert.equal(f.calls().match(/ apply -f -$/gm)?.length, 1)
})

test('a new Minikube node gets an unused address if LocalNets started first', t => {
  const f = fixture(t)
  dockerMock(f)
  f.mock('minikube', '[[ "$1" == start ]]')
  f.mock('kubectl', shell`
case "$*" in
  *'get statefulset/guardian'*) printf 'statefulset.apps/guardian';;
  *'get namespace test-namespace'*) printf 'namespace/test-namespace';;
  *'get service whctl-share-'*) exit 0;;
  *'apply -f -'*) cat >/dev/null;;
  *) exit 90;;
esac`)
  const result = f.run(['start'], { WHCTL_SHARED_NETWORK: 'devnet-test' })
  assert.equal(result.code, 0, result.output)
  assert.match(f.calls(), /minikube start .*--network devnet-test --static-ip 172\.20\.0\.3/)
})

test('port discovery uses TCP and preserves IPv6 loopback', t => {
  const f = fixture(t)
  f.chain('alpha', {
    name: 'test_alpha',
    services: { algod: { ports: [{ target: 8080, protocol: 'udp' }, { target: 8080 }] } },
  })
  dockerMock(f)
  const result = f.run(['ports'], { ENDPOINT: '[::]:32101' })
  assert.equal(result.code, 0)
  assert.match(result.output, /alpha\s+algod\s+\[::1\]:32101/)
  assert.match(f.run(['ports'], { ENDPOINT: '127.0.0.1:65536' }).output, /alpha\s+algod\s+-/)
  assert.equal(f.run(['network'], { IDENTITY_EXIT: '1' }).code, 1)
})

test('targeted port lookup inspects only the requested chain', t => {
  const f = fixture(t)
  f.chain('alpha')
  f.chain('beta')
  dockerMock(f)
  const result = f.run(['ports', 'alpha'])
  assert.equal(result.code, 0, result.output)
  assert.match(result.output, /alpha\s+algod\s+127\.0\.0\.1:32101/)
  assert.doesNotMatch(f.calls(), /sandbox_beta/)
  assert.equal(f.run(['ports', '--unknown']).code, 2)
})

test('chain list checks Docker and Compose availability once per listing', t => {
  const f = fixture(t)
  f.chain('alpha')
  f.chain('beta')
  dockerMock(f)
  const result = f.run(['chain', 'list'])
  assert.equal(result.code, 0, result.output)
  assert.match(result.output, /alpha\s+running/)
  assert.match(result.output, /beta\s+running/)
  assert.equal(f.calls().match(/^docker info$/gm)?.length, 1)
  assert.equal(f.calls().match(/^docker compose version$/gm)?.length, 1)
})

test('chain wait requires healthy RPCs and returns 124 when a stopped chain times out', t => {
  const f = fixture(t)
  f.chain('alpha', {
    name: 'test_alpha',
    services: { algod: { ports: [8080, 7833, 8980].map(target => ({ target })) } },
  })
  dockerMock(f)
  f.mock('curl', 'exit 0')
  const stopped = { RUNNING: '' }
  assert.equal(f.run(['chain', 'health', 'alpha'], stopped).code, 1)
  assert.equal(f.run(['chain', 'health', '--all'], stopped).code, 0)
  const expired = f.run(['chain', 'wait', 'alpha', '1'], stopped)
  assert.equal(expired.code, 124, expired.output)
  assert.match(expired.output, /Timed out waiting for 'alpha'/)
  assert.equal(f.run(['chain', 'wait', 'alpha', '0']).code, 2)
  assert.equal(f.run(['chain', 'wait', 'missing', '4']).code, 3)

  const ready = f.run(['chain', 'wait', 'alpha', '4'])
  assert.equal(ready.code, 0, ready.output)
  assert.match(ready.output, /AlgoKit alpha: healthy/)
  assert.match(f.calls(), /curl .*\/v1\/wallets/)
  assert.match(f.calls(), /curl .*:32103\/health/)
})

test('health all checks every chain even when Compose exec reads stdin', t => {
  const f = fixture(t)
  for (const name of ['alpha', 'beta']) {
    f.chain(name, {
      name: `test_${name}`,
      services: { algod: { ports: [8080, 7833, 8980].map(target => ({ target })) } },
    })
  }
  dockerMock(f)
  f.mock('curl', 'exit 0')
  const result = f.run(['chain', 'health', '--all'])
  assert.equal(result.code, 0, result.output)
  assert.match(result.output, /AlgoKit alpha: healthy/)
  assert.match(result.output, /AlgoKit beta: healthy/)
})

test('chain smoke confirms a devnet payment and refuses non-DevMode networks', t => {
  const f = fixture(t)
  f.chain('alpha')
  const address = 'A'.repeat(58)
  const txid = 'B'.repeat(52)
  f.mock('docker', shell`
case "$1" in
  info|ps) exit 0;;
  compose)
    if [[ "$2" == version ]]; then exit 0; fi
    case "$*" in
      *'config --format json') cat "$5";;
      *'port algod 8080') printf '127.0.0.1:32101\n';;
      *'exec -T algod curl '*'/genesis') echo '{"devmode":true}';;
      *'exec -T algod curl '*'/v2/transactions/pending/${txid}') echo '{"confirmed-round":2}';;
      *'goal account list') printf '[online] ${address} ${address} 1000000 microAlgos\n';;
      *'goal clerk send'*) printf 'Transaction ${txid} committed in round 2\n';;
      *) exit 90;;
    esac;;
  *) exit 90;;
esac`)
  f.mock('curl', shell`
case "$*" in
  *'/genesis') printf '{"devmode":%s}' "$DEV_MODE";;
  *'/v2/transactions/pending/${txid}') printf '{"confirmed-round":2}';;
  *) exit 90;;
esac`)
  const refused = f.run(['chain', 'smoke', 'alpha'], { DEV_MODE: 'false' })
  assert.equal(refused.code, 1, refused.output)
  assert.doesNotMatch(f.calls(), /goal clerk send/)
  const confirmed = f.run(['chain', 'smoke', 'alpha'], { DEV_MODE: 'true' })
  assert.equal(confirmed.code, 0, confirmed.output)
  assert.match(confirmed.output, /confirmed in round 2/)
  const manager = f.run(['smoke', 'algorand', 'alpha'], { WHCTL_CONTAINER: '1' })
  assert.equal(manager.code, 0, manager.output)
  assert.match(f.calls(), /exec -T algod curl .*127\.0\.0\.1:8080\/v2\/transactions\/pending/)
  assert.match(f.calls(), new RegExp(`goal clerk send -f ${address} -t ${address} -a 1`))
})

test('wallet commands expose public data by default and transfer using the selected wallet', t => {
  const f = fixture(t)
  f.chain('alpha')
  const sender = 'A'.repeat(58)
  const recipient = 'B'.repeat(58)
  f.mock('docker', shell`
case "$*" in
  info|ps\ *) exit 0;;
  'compose version') exit 0;;
  *'config --format json') cat "$5";;
  *'ps --status running --services')
    if [[ "$*" != *' -p test_beta '* || "$BETA_RUNNING" == true ]]; then printf 'algod\n'; fi;;
  *'exec -T algod curl '*'/genesis') printf '{"devmode":%s}' "$DEV_MODE";;
  *'exec -T algod goal wallet new '*) printf 'Created wallet alice\n';;
  *'exec -T algod goal wallet rename -- alice alice-dev') printf 'Renamed wallet\n';;
  *'exec -T algod goal account new '*) printf 'Created new account with address ${sender}\n';;
  *'exec -T algod goal wallet list') printf 'Wallet: alice\n';;
  *'exec -T algod goal account list '*)
    printf '[online]\t${sender}\t${sender}\t1000000 microAlgos\n'
    case "$*" in *--info) printf 'Minimum Balance:\t100000 microAlgos\n';; esac;;
  *'exec -T algod goal account export '*) printf 'mock private mnemonic\n';;
  *'exec -T algod goal clerk send '*) printf 'Sent 1 MicroAlgos from account ${sender}. Fee set to 1000\nTransaction confirmed\n';;
  *'exec -T algod goal asset send '*) printf 'Issued transaction from account ${sender} (fee 1000)\nTransaction confirmed\n';;
  *'exec -T algod sh -c '*) printf '{"amount":500000,"assets":[{"asset-id":7,"amount":3}]}';;
  *) exit 90;;
esac`)
  const env = { DEV_MODE: 'true' }
  assert.equal(f.run(['transfer', 'algorand', 'alpha', 'alice', sender, recipient, '-1'], env).code, 2)
  assert.equal(f.calls(), '')

  const denied = f.run(['wallet', 'key', 'alpha', 'alice', sender], { DEV_MODE: 'false' })
  assert.equal(denied.code, 1)
  assert.doesNotMatch(f.calls(), /account export/)
  assert.deepEqual(f.run(['wallet', 'create', 'alpha', 'alice'], env), { code: 0, output: sender + '\n' })
  assert.match(f.calls(), /wallet new --unencrypted --no-display-seed alice/)
  assert.deepEqual(f.run(['wallet', 'rename', 'alpha', 'alice', 'alice-dev'], env),
    { code: 0, output: 'Renamed wallet\n' })
  assert.match(f.calls(), / -p test_alpha exec -T algod goal wallet rename -- alice alice-dev/)
  const beforeInvalidRename = f.calls().length
  assert.equal(f.run(['wallet', 'rename', 'alpha', 'unencrypted-default-wallet', 'faucet'], env).code, 2)
  assert.equal(f.run(['wallet', 'rename', 'alpha', 'alice', '--help'], env).code, 2)
  assert.equal(f.calls().length, beforeInvalidRename)
  assert.match(f.run(['wallet', 'list', 'alpha'], env).output, /Wallet: alice/)
  assert.match(f.run(['wallet', 'accounts', 'alpha', 'alice'], env).output, /1000000 microAlgos/)
  assert.match(f.run(['wallet', 'accounts', 'alpha', 'alice', '--human'], env).output, /\t1 ALGO\n/)
  const faucet = f.run(['wallet', 'faucet', 'alpha'], env)
  assert.equal(faucet.code, 0, faucet.output)
  assert.match(faucet.output, /1000000 microAlgos/)
  assert.equal(f.run(['wallet', 'faucet', 'alpha', '--info'], env).code, 0)
  assert.match(f.calls(), /account list --wallet=unencrypted-default-wallet --info/)
  for (const flags of [['--info', '--human'], ['--human', '--info']]) {
    const formatted = f.run(['wallet', 'faucet', 'alpha', ...flags], env)
    assert.equal(formatted.code, 0, formatted.output)
    assert.match(formatted.output, /Minimum Balance:\t0\.1 ALGO/)
  }
  assert.doesNotMatch(f.calls(), /account export/)
  assert.equal(f.run(['wallet', 'faucet-key', 'alpha', 'invalid'], env).code, 2)
  assert.match(f.run(['wallet', 'faucet-key', 'alpha', sender], env).output, /mock private mnemonic/)
  assert.match(f.calls(), /account export --wallet=unencrypted-default-wallet --address=/)
  assert.match(f.run(['wallet', 'balance', 'alpha', recipient], env).output, /500000 microALGO\nAsset 7: 3 base units/)
  assert.deepEqual(f.run(['wallet', 'balance', 'alpha', recipient, '--human'], env),
    { code: 0, output: '0.5 ALGO\nAsset 7: 3 base units\n' })
  assert.deepEqual(f.run(['wallet', 'key', 'alpha', sender], env), { code: 0, output: 'mock private mnemonic\n' })
  f.chain('beta')
  assert.deepEqual(f.run(['wallet', 'key', sender], env), { code: 0, output: 'mock private mnemonic\n' })
  const ambiguous = f.run(['wallet', 'key', sender], { ...env, BETA_RUNNING: 'true' })
  assert.equal(ambiguous.code, 1, ambiguous.output)
  assert.match(ambiguous.output, /Multiple LocalNets are running/)
  const missing = f.run(['wallet', 'key', 'alpha', recipient], env)
  assert.equal(missing.code, 1, missing.output)
  assert.match(missing.output, /was not found in an accessible wallet/)
  assert.match(f.run(['wallet', 'key', 'alpha', 'alice', sender], env).output, /mock private mnemonic/)
  assert.equal(f.run(['wallet', 'fund', 'alpha', recipient, '500000'], env).code, 0)
  assert.match(f.run(['wallet', 'fund', 'alpha', recipient, '1', '--human'], env).output,
    /Sent 0\.000001 ALGO .*Fee set to 0\.001 ALGO/)
  assert.equal(f.run(['transfer', 'algorand', 'alpha', 'alice', sender, recipient, '500000'], env).code, 0)
  assert.equal(f.run(['transfer', 'algorand', 'alpha', 'alice', sender, recipient, '3', '--asset', '7'], env).code, 0)
  assert.match(f.calls(), /clerk send --wallet=unencrypted-default-wallet/)
  assert.match(f.calls(), /clerk send --wallet=alice/)
  assert.match(f.calls(), /asset send --assetid=7 --wallet=alice/)

  const multi = { ...env, BETA_RUNNING: 'true' }
  assert.equal(f.run(['wallet', 'list'], multi).code, 1)
  assert.equal(f.run(['use', 'algorand', 'beta'], multi).code, 0)
  assert.deepEqual(f.run(['use', 'algorand'], multi), { code: 0, output: 'beta\n' })
  assert.equal(f.run(['wallet', 'rename', 'alice', 'alice-dev'], multi).code, 0)
  assert.match(f.calls(), / -p test_beta exec -T algod goal wallet rename -- alice alice-dev/)
  assert.equal(f.run(['use', 'algorand', 'missing'], multi).code, 3)
  assert.equal(f.run(['wallet', 'list'], multi).code, 0)
  assert.equal(f.run(['wallet', 'create', 'alice'], multi).output, sender + '\n')
  assert.equal(f.run(['wallet', 'accounts', 'alice'], multi).code, 0)
  assert.equal(f.run(['wallet', 'add-account', 'alice'], multi).code, 0)
  assert.equal(f.run(['wallet', 'faucet', '--info'], multi).code, 0)
  assert.equal(f.run(['wallet', 'faucet-key', sender], multi).code, 0)
  assert.equal(f.run(['wallet', 'key', sender], multi).code, 0)
  assert.equal(f.run(['wallet', 'balance', recipient], multi).code, 0)
  assert.equal(f.run(['wallet', 'fund', recipient, '10'], multi).code, 0)
  assert.equal(f.run(['transfer', 'algorand', 'alice', sender, recipient, '10'], multi).code, 0)
  assert.equal(f.run(['transfer', 'algorand', 'alice', sender, recipient, '3', '--asset', '7'], multi).code, 0)
  assert.match(f.calls(), / -p test_beta exec -T algod goal asset send --assetid=7 /)
  const beforeInferred = f.calls().length
  assert.equal(f.run(['transfer', sender, recipient, '10'], multi).code, 0)
  assert.equal(f.run(['transfer', sender, recipient, '3', '--chain', 'alpha', '--asset', '7'], multi).code, 0)
  const humanTransfer = f.run(['transfer', sender, recipient, '3', '--human', '--chain', 'alpha', '--asset', '7'], multi)
  assert.equal(humanTransfer.code, 0, humanTransfer.output)
  assert.match(humanTransfer.output, /\(fee 0\.001 ALGO\)/)
  assert.equal(f.run(['transfer', 'algorand', sender, recipient, '10'], multi).code, 0)
  const inferred = f.calls().slice(beforeInferred)
  assert.match(inferred, / -p test_beta exec -T algod goal clerk send --wallet=alice/)
  assert.match(inferred, / -p test_alpha exec -T algod goal asset send --assetid=7 --wallet=alice/)
  const beforeUnknown = f.calls().length
  const unknown = f.run(['transfer', recipient, sender, '10'], multi)
  assert.equal(unknown.code, 1, unknown.output)
  assert.match(unknown.output, /was not found in an accessible wallet/)
  assert.equal(f.run(['transfer', sender, recipient, '3', '--asset', '7', '--asset', '8'], multi).code, 2)
  assert.equal(f.run(['transfer', 'alpha', sender, recipient, '10'], multi).code, 2)
  assert.doesNotMatch(f.calls().slice(beforeUnknown), /goal (clerk|asset) send/)
  const beforeOverride = f.calls().length
  assert.equal(f.run(['wallet', 'list', 'alpha'], multi).code, 0)
  assert.match(f.calls().slice(beforeOverride), / -p test_alpha exec -T algod goal wallet list/)
  assert.equal(f.run(['use', 'algorand', '--clear'], multi).code, 0)
  assert.equal(f.run(['wallet', 'list'], multi).code, 1)
  assert.equal(f.run(['wallet', 'list'], env).code, 0)
})

test('a fresh legacy chain uses dynamic loopback ports without rewriting its config', t => {
  const f = fixture(t)
  const config = {
    name: 'test_alpha',
    services: {
      algod: {
        ports: [{ target: 8080, published: '4001', mode: 'ingress' }],
        environment: { SAMPLE: '$value' },
      },
    },
  }
  const dir = f.chain('alpha', config)
  dockerMock(f)
  const result = f.run(['chain', 'start', 'alpha'], { PRESENT: '', RUNNING: '' })
  assert.equal(result.code, 0, result.output)
  assert.deepEqual(f.composeInput().services.algod, {
    ports: [{ target: 8080, host_ip: '127.0.0.1' }],
    environment: { SAMPLE: '$$value' },
  })
  assert.deepEqual(JSON.parse(readFileSync(join(dir, 'compose.yml'), 'utf8')), config)
})

test('delete all checks every chain before deleting the cluster or any chain', t => {
  const f = fixture(t)
  f.chain('alpha')
  f.chain('beta', {
    name: 'test_beta',
    services: { algod: {} },
    networks: { shared: { name: 'other_network', external: true } },
  })
  dockerMock(f)
  f.mock('minikube', 'exit 0')
  const result = f.run(['delete', 'all', '--yes'], { DRAIN_STDIN: 'yes' })
  assert.equal(result.code, 1)
  assert.match(result.output, /Unsafe shared network/)
  assert.doesNotMatch(f.calls(), /minikube delete| down --volumes/)
})

test('remove all and legacy clean remove only empty networks labeled for the profile', t => {
  const f = fixture(t)
  f.mock('ss', 'exit 0')
  f.mock('pgrep', 'exit 1')
  f.mock('minikube', '[[ "$*" == "delete -p test-profile" ]]')
  f.mock('docker', shell`
case "$*" in
  info) exit 0;;
  *'label=io.whctl.profile=test-profile'*) printf 'empty-id\noccupied-id\n';;
  *'label=created_by.minikube.sigs.k8s.io=true --filter label=name.minikube.sigs.k8s.io=test-profile'*) printf 'empty-id\n';;
  'network inspect '*empty-id) printf 'devnet 0\n';;
  'network inspect '*occupied-id) printf 'with-codex 1\n';;
  'network rm empty-id') exit 0;;
  *) exit 90;;
esac`)
  assert.equal(f.run(['remove', 'all']).code, 2)
  assert.equal(f.calls(), '')
  const interactive = f.run(['remove', 'all'], {}, script, 'yes\n')
  assert.equal(interactive.code, 0, interactive.output)
  assert.match(interactive.output, /Continue\? \[y\/N\]/)
  assert.match(interactive.output, /Removed Docker network 'devnet'/)
  const result = f.run(['clean', '--yes'])
  assert.equal(result.code, 0, result.output)
  assert.match(result.output, /Removed Docker network 'devnet'/)
  assert.match(result.output, /Keeping Docker network 'with-codex'/)
  const legacy = f.run(['delete', 'all', '--yes'])
  assert.equal(legacy.code, 0, legacy.output)
  assert.equal(f.calls().match(/^docker network rm empty-id$/gm)?.length, 2)
  assert.equal(f.calls().match(/^docker network ls /gm)?.length, 4)
  assert.doesNotMatch(f.calls(), /network rm occupied-id|prune/)
})

test('destructive prompts default to cancellation without contacting services', t => {
  const f = fixture(t)
  for (const [args, scope] of [
    [['clean'], /unused managed Docker bridges/],
    [['remove', 'all'], /unused managed Docker bridges/],
    [['reset', 'wormhole'], /Minikube profile 'test-profile'/],
    [['delete', 'algorand'], /all AlgoKit LocalNets/],
    [['delete', 'all'], /Minikube profile 'test-profile' and all AlgoKit/],
    [['chain', 'reset', 'alpha'], /LocalNet 'alpha'/],
    [['chain', 'delete', '--all'], /all AlgoKit LocalNets/],
    [['chain', 'remove', 'alpha'], /LocalNet 'alpha'.*chain configuration/],
    [['devnet-down'], /Tilt down can remove Kubernetes resources/],
  ] as const) {
    const result = f.run([...args], {}, script, '\n')
    assert.equal(result.code, 2, result.output)
    assert.match(result.output, scope)
    assert.match(result.output, /Continue\? \[y\/N\]/)
    assert.match(result.output, /Cancelled/)
  }
  const piped = f.run(['clean'])
  assert.match(piped.output, /Pass --yes/)
  const installer = f.run(['bootstrap', '--install'], {}, script, 'n\n')
  assert.equal(installer.code, 2, installer.output)
  assert.match(installer.output, /Type INSTALL to allow upstream setup/)
  assert.equal(f.calls(), '')
})

test('install asks before replacing an executable and diagnostics refuses an existing directory', t => {
  const f = fixture(t)
  const bin = join(f.root, '.local', 'bin')
  mkdirSync(bin, { recursive: true })
  const installed = join(bin, 'whctl')
  writeFileSync(installed, 'previous install', { mode: 0o755 })
  const cancelled = f.run(['install'], {}, script, 'n\n')
  assert.equal(cancelled.code, 2, cancelled.output)
  assert.match(cancelled.output, /Replace the existing executable/)
  assert.equal(readFileSync(installed, 'utf8'), 'previous install')
  assert.equal(f.run(['install', '--yes']).code, 0)
  assert.deepEqual(readFileSync(installed), readFileSync(script))

  const existing = join(f.root, 'reports')
  mkdirSync(existing)
  const report = join(existing, 'disk.txt')
  writeFileSync(report, 'saved report')
  const result = f.run(['diagnostics', existing])
  assert.equal(result.code, 1)
  assert.match(result.output, /Choose a new directory/)
  assert.equal(readFileSync(report, 'utf8'), 'saved report')
})

test('remove all tears down stopped chains even when retired directories sort last', t => {
  const f = fixture(t)
  const active = f.chain('alpha')
  const retired = f.chain('zz.retired-20261126')
  dockerMock(f)
  f.mock('ss', 'exit 0')
  f.mock('pgrep', 'exit 1')
  f.mock('minikube', '[[ "$*" == "delete -p test-profile" ]]')
  const result = f.run(['remove', 'all', '--yes'], { RUNNING: '' })
  assert.equal(result.code, 0, result.output)
  assert.match(f.calls(), /^minikube delete -p test-profile$/m)
  assert.match(f.calls(), /-p test_alpha down --volumes/)
  assert.throws(() => readFileSync(join(active, 'compose.yml')), { code: 'ENOENT' })
  assert.doesNotThrow(() => readFileSync(join(retired, 'compose.yml')))
})

test('chain remove accepts AlgoKit template mounts and rejects unexpected writable mounts', t => {
  const f = fixture(t)
  const mounts = [
    ['algod_config.json', '/etc/algorand/config.json'],
    ['algod_network_template.json', '/etc/algorand/template.json'],
    ['conduit.yml', '/etc/algorand/conduit.yml'],
    ['goal_mount', '/root/goal_mount'],
  ]
  for (const name of ['valid', 'invalid']) {
    const dir = f.chain(name)
    writeFileSync(join(dir, 'compose.yml'), JSON.stringify({
      name: `test_${name}`,
      services: {
        algod: {
          volumes: mounts.map(([file, target]) => ({
            type: 'bind',
            source: join(dir, file),
            target: name === 'invalid' ? '/different' : target,
          })),
        },
      },
    }))
  }
  dockerMock(f)
  const invalid = f.run(['chain', 'remove', 'invalid', '--yes'])
  assert.equal(invalid.code, 1)
  assert.match(invalid.output, /Unexpected writable bind mount/)
  assert.doesNotMatch(f.calls(), / down --volumes/)
  const valid = f.run(['chain', 'remove', 'valid', '--yes'])
  assert.equal(valid.code, 0, valid.output)
  assert.match(f.calls(), /-p test_valid down --volumes/)
})

test('start distinguishes a Kubernetes error from an absent Guardian', t => {
  const f = fixture(t)
  dockerMock(f)
  f.mock('minikube', '[[ "$*" == "-p test-profile status" ]]')
  f.mock('kubectl', 'printf "API forbidden\\n" >&2; exit 1')
  const result = f.run(['start'])
  assert.equal(result.code, 1)
  assert.match(result.output, /API forbidden/)
  assert.match(f.calls(), /kubectl --context=test-profile -n test-namespace get statefulset\/guardian/)
})

test('background Tilt launched by reset all releases the chain operation lock', t => {
  const f = fixture(t)
  const repo = join(f.root, 'wormhole')
  mkdirSync(repo)
  writeFileSync(join(repo, 'Tiltfile'), '')
  dockerMock(f)
  f.mock('minikube', 'exit 0')
  f.mock('kubectl', 'printf "test-profile\\n"')
  f.mock('ss', 'exit 0')
  f.mock('pgrep', 'exit 1')
  f.mock('tilt', "trap 'exit 0' TERM\nwhile :; do sleep 0.1; done")

  try {
    const result = f.run(['reset', 'all', '--yes'], { WHCTL_REPO: repo })
    assert.equal(result.code, 0, result.output)
    assert.match(result.output, /Tilt started in background/)
    const lock = join(f.root, 'state', 'chain-operations.lock')
    assert.equal(spawnSync('flock', ['-n', lock, 'true']).status, 0)
  } finally {
    assert.equal(f.run(['devnet-stop']).code, 0)
  }
})

test('devnet-up reports the missing Tiltfile and accepts a checkout override', t => {
  const f = fixture(t)
  const result = f.run(['devnet-up', '--foreground'])
  assert.equal(result.code, 1)
  assert.match(result.output, /Wormhole Tiltfile not found at .*\/wormhole\/Tiltfile/)
  assert.match(result.output, /Set WHCTL_REPO/)

  const repo = join(f.root, 'Wormhole checkout')
  mkdirSync(repo)
  writeFileSync(join(repo, 'Tiltfile'), '')
  f.mock('minikube', 'exit 0')
  f.mock('kubectl', 'printf "%s\\n" "${MOCK_CONTEXT:-test-profile}"')
  f.mock('ss', 'exit 0')
  f.mock('pgrep', 'exit 1')
  f.mock('tilt', 'pwd')
  const wrong = f.run(['devnet-up', '--foreground'], { WHCTL_REPO: repo, MOCK_CONTEXT: 'other' })
  assert.equal(wrong.code, 1)
  assert.match(wrong.output, /kubectl config use-context test-profile/)
  assert.doesNotMatch(f.calls(), /^tilt /m)
  const ready = f.run(['devnet-up', '--foreground'], { WHCTL_REPO: repo })
  assert.equal(ready.code, 0, ready.output)
  assert.equal(ready.output.trim(), repo)
  assert.match(f.calls(), /^tilt up -- --algorand --num=1 --namespace=test-namespace$/m)
  const custom = f.run(['devnet-up', '--foreground', '--', '--num=2'], { WHCTL_REPO: repo })
  assert.equal(custom.code, 0, custom.output)
  assert.match(f.calls(), /^tilt up -- --num=2 --namespace=test-namespace$/m)
  const env = { WHCTL_REPO: repo }
  for (const flag of ['--namespace=other', '-namespace=other', '--namespace', '--']) {
    assert.equal(f.run(['devnet-up', '--foreground', '--', flag], env).code, 2)
  }
  assert.equal(f.run(['devnet-down', '--yes'], env).code, 0)
  assert.match(f.calls(), /^tilt down -- --namespace=test-namespace$/m)
})

test('devnet-up provisions Minikube registry discovery and preserves custom discovery', t => {
  const f = fixture(t)
  const repo = join(f.root, 'wormhole')
  mkdirSync(repo)
  writeFileSync(join(repo, 'Tiltfile'), '')
  f.mock('docker', '[[ "$*" == "port test-profile 5000/tcp" ]] && printf "127.0.0.1:32803\\n"')
  f.mock('minikube', '[[ "$*" == *"addons enable registry" ]] && touch "$MOCK_LOG.registry"; exit 0')
  f.mock('kubectl', shell`
case "$*" in
  'config current-context') printf 'test-profile';;
  *'get node test-profile'*) printf 'containerd://2.3.4';;
  *'get configmap local-registry-hosting'*) printf '%s' "$DISCOVERY";;
  *'rollout status daemonset/registry-proxy'*) exit 0;;
  *'apply -f -'*) cat >> "$MOCK_LOG";;
  *) exit 90;;
esac`)
  f.mock('curl', '[[ -f "$MOCK_LOG.registry" ]]')
  f.mock('ss', 'exit 0')
  f.mock('pgrep', 'exit 1')
  f.mock('tilt', 'exit 0')

  const args = ['devnet-up', '--foreground']
  const custom = f.run(args, { WHCTL_REPO: repo, DISCOVERY: '|host: "my-registry:5000"' })
  assert.equal(custom.code, 0, custom.output)
  assert.doesNotMatch(f.calls(), /addons enable|apply -f/)

  for (const discovery of ['', 'true|host: "127.0.0.1:12345"']) {
    const result = f.run(args, { WHCTL_REPO: repo, DISCOVERY: discovery })
    assert.equal(result.code, 0, result.output)
    assert.match(result.output, /Tilt will push images to the Minikube registry at 127\.0\.0\.1:32803/)
  }
  assert.equal(f.calls().match(/addons enable registry/g)?.length, 1)
  assert.equal(f.calls().match(/apply -f -/g)?.length, 2)
  assert.match(f.calls(), /host: "127\.0\.0\.1:32803"/)
  assert.match(f.calls(), /hostFromContainerRuntime: "127\.0\.0\.1:5000"/)
})

test('health requires both RPCs and validates Ethereum JSON-RPC responses', t => {
  const f = fixture(t)
  f.mock('minikube', 'exit 0')
  f.mock('kubectl', shell`
case "$*" in
  *' get statefulset/'*) printf '1|1';;
  *' port-forward '*)
    if [[ "$*" == *svc/algorand* && "$MISSING_SERVICE" == 1 ]]; then exit 1; fi
    printf 'Forwarding from 127.0.0.1:32101 -> 8545\n'
    exec sleep 10;;
  *) exit 90;;
esac`)
  f.mock('curl', shell`
if [[ "$*" == *eth_blockNumber* ]]; then
  default='{"jsonrpc":"2.0","id":1,"result":"0xabc"}'
  printf '%s\n' "\${ETH_RESPONSE-$default}"
fi`)
  const healthy = f.run(['health'])
  assert.equal(healthy.code, 0, healthy.output)
  const missing = f.run(['health'], { MISSING_SERVICE: '1' })
  assert.equal(missing.code, 1)
  assert.match(missing.output, /algorand:4001 port-forward probe unavailable/)
  const invalid = f.run(['health'], { ETH_RESPONSE: '{"result":"garbage"}' })
  assert.equal(invalid.code, 1)
  assert.match(invalid.output, /invalid block number response/)
})

test('Docker manager checks RPCs from algod and keeps host port output', t => {
  const f = fixture(t)
  f.chain('alpha', {
    name: 'test_alpha',
    services: { algod: { ports: [{ target: 8080 }, { target: 7833 }] }, indexer: { ports: [{ target: 8980 }] } },
  })
  dockerMock(f)
  f.mock('curl', 'exit 91')
  const env = { WHCTL_CONTAINER: '1' }
  for (const args of [['wait', 'algorand', 'alpha', '5'], ['chain', 'genesis']]) {
    const result = f.run(args, env)
    assert.equal(result.code, 0, result.output)
  }
  assert.match(f.calls(), /exec -T algod curl .*127\.0\.0\.1:8080\/versions/)
  assert.match(f.calls(), /exec -T algod curl .*127\.0\.0\.1:7833\/v1\/wallets/)
  assert.match(f.calls(), /exec -T algod curl .*indexer:8980\/health/)
  assert.doesNotMatch(f.calls(), /^curl |network connect/m)
  assert.match(f.run(['ports', 'alpha'], env).output, /127\.0\.0\.1:32101/)
})

test('Docker manager isolates unsaved chains and restores only the selected bridge after reset', t => {
  const f = fixture(t)
  f.chain('alpha')
  f.chain('beta')
  dockerMock(f)
  const env = { WHCTL_CONTAINER: '1', WHCTL_SHARED_NETWORK: undefined }
  assert.equal(f.run(['stop', 'all'], env).code, 1)
  assert.equal(f.calls(), '')
  assert.equal(f.run(['start', 'algorand', 'beta'], env).code, 0)
  assert.doesNotMatch(f.calls(), /network connect|name.minikube/)
  assert.equal(f.run(['share', 'alpha', '--network', 'dev-net'], env).code, 0)
  rmSync(join(f.root, 'commands.shared.dev-net.ab1234567890'))
  const reset = ['reset', 'algorand', 'alpha']
  assert.equal(f.run(reset, env).code, 2)
  assert.doesNotMatch(f.calls(), /down --volumes/)
  const result = f.run([...reset, '--yes'], env)
  assert.equal(result.code, 0, result.output)
  assert.equal(f.calls().match(/--alias alpha-algod dev-net/g)?.length, 2)
  assert.doesNotMatch(f.calls(), /-p test_beta down|--alias beta-/)
})

test('Docker installer preserves a native CLI and the wrapper handles TTY, quoting and exit status', t => {
  const f = fixture(t)
  const dir = join(f.root, 'checkout with spaces', 'scripts')
  mkdirSync(dir, { recursive: true })
  for (const name of ['install.sh', 'whctl-docker']) {
    copyFileSync(fileURLToPath(new URL('../scripts/' + name, import.meta.url)), join(dir, name))
  }
  const bin = join(f.root, '.local/bin')
  mkdirSync(bin, { recursive: true })
  writeFileSync(join(bin, 'whctl'), 'native')
  const installer = join(dir, 'install.sh')
  const defaults = { WHCTL_STATE: undefined, WHCTL_ALGOKIT_HOME: undefined }
  assert.equal(f.run([], defaults, installer).code, 0)
  for (const name of ['state', 'algokit']) {
    const storage = statSync(join(dir, '..', 'storage', name))
    assert.ok(storage.isDirectory())
    assert.equal(storage.mode & 0o777, 0o700)
  }
  assert.equal(readFileSync(join(bin, 'whctl'), 'utf8'), 'native')
  f.mock('stat', 'echo 42')
  f.mock('docker', shell`
[[ "$PWD" == "$HOME/checkout with spaces" ]] || exit 91
printf '<%s>' "$@"
exit 37`)
  const wrapper = join(bin, 'whctl-docker')
  const piped = f.run(['wallet', 'list', 'two words', '', '*'], {}, wrapper)
  assert.equal(piped.code, 37, piped.output)
  assert.match(piped.output, /<-T><whctl><wallet><list><two words><><\*>/)
  const interactive = f.run(['remove', 'algorand', 'alpha'], {}, wrapper, 'n\n')
  assert.equal(interactive.code, 37, interactive.output)
  assert.doesNotMatch(interactive.output, /<-T>/)
})

test('Docker wrapper refreshes stale templates only on creation or explicit update', t => {
  const f = fixture(t)
  const wrapper = fileURLToPath(new URL('../scripts/whctl-docker', import.meta.url))
  f.mock('stat', 'echo 42')
  f.mock('docker', shell`
case "$*" in
  'image inspect '*) echo "$BUILT";;
  *' build '*) exit "\${BUILD_EXIT:-0}";;
  *' run '*) echo ran;;
  *) exit 90;;
esac`)
  const old = { BUILT: '2024-01-01T00:00:00Z' }
  const args = ['create', 'algorand', 'demo']
  assert.equal(f.run(['status'], old, wrapper).code, 0)
  assert.equal(f.run(args, { ...old, WHCTL_AUTO_UPDATE: '0' }, wrapper).code, 0)
  assert.doesNotMatch(f.calls(), /image inspect| build /)
  assert.equal(f.run(args, { BUILT: new Date().toISOString() }, wrapper).code, 0)
  assert.doesNotMatch(f.calls(), / build /)
  const offline = f.run(args, { ...old, BUILD_EXIT: '9' }, wrapper)
  assert.equal(offline.code, 0, offline.output)
  assert.match(offline.output, /previous local image/)
  assert.match(f.calls(), /build --pull --build-arg ALGOKIT_REFRESH=\d{4}-\d{2}-\d{2} whctl/)
  assert.equal(f.run(['chain', 'create', 'demo'], { BUILD_EXIT: '9' }, wrapper).code, 1)
  assert.equal(f.run(['update'], { BUILD_EXIT: '9' }, wrapper).code, 9)
  assert.match(f.calls(), /build --pull --no-cache whctl/)
})

test('Docker doctor detects unavailable templates even when the CLI is installed', t => {
  const f = fixture(t)
  dockerMock(f)
  f.mock('algokit', 'exit 0')
  f.mock('python3', shell`
case "$*" in
  *'import algokit.core.sandbox'*) exit 1;;
  *) exit 0;;
esac`)
  const result = f.run(['doctor'], { WHCTL_CONTAINER: '1' })
  assert.equal(result.code, 1, result.output)
  assert.match(result.output, /Cannot import AlgoKit templates.*docker compose build whctl/)
  assert.match(f.calls(), /python3 -c import algokit.core.sandbox/)
})

test('named start and restart optionally wait outside the lock and detach probe stdin', t => {
  const f = fixture(t)
  f.chain('alpha', {
    name: 'test_alpha',
    services: { algod: { ports: [8080, 7833, 8980].map(target => ({ target })) } },
  })
  dockerMock(f)
  f.mock('curl', 'flock -n "$WHCTL_STATE/chain-operations.lock" true')
  const plain = f.run(['start', 'algorand', 'alpha'])
  assert.equal(plain.code, 0, plain.output)
  assert.doesNotMatch(plain.output, /Waiting|whctl wait/)
  assert.doesNotMatch(f.calls(), /goal node status/)
  for (const args of [['start', 'algorand'], ['restart', 'algorand'], ['chain', 'start'], ['chain', 'restart']]) {
    const result = f.run([...args, 'alpha', '--wait'])
    assert.equal(result.code, 0, result.output)
    assert.match(result.output, /Waiting up to 180s[\s\S]*AlgoKit alpha: healthy/)
  }
  // The mock Compose exec reads stdin. Under a terminal it must see EOF.
  const tty = f.run(['wait', 'algorand', 'alpha', '4'], {}, script, '')
  assert.equal(tty.code, 0, tty.output)
  const failed = f.run(['restart', 'algorand', 'alpha', '--wait'], { RUNNING: '' })
  assert.equal(failed.code, 3, failed.output)
  assert.doesNotMatch(failed.output, /Waiting/)
  f.mock('timeout', 'exit 124')
  const timed = f.run(['restart', 'algorand', 'alpha', '--wait'])
  assert.equal(timed.code, 124, timed.output)
  assert.match(timed.output, /Health probe.*exceeded/)
  assert.doesNotMatch(f.calls(), /down --volumes/)
})
