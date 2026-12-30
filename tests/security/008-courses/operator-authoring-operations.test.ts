import { spawnSync } from 'node:child_process'
import { readFile } from 'node:fs/promises'
import { resolve } from 'node:path'

const root = process.cwd()
const probePath = resolve(
  root,
  'supabase/tests/008-courses/phase-1-operator-authoring-operations.sql',
)

function docker(args: string[], input?: string) {
  const result = spawnSync('docker', args, {
    cwd: root,
    encoding: 'utf8',
    input,
    maxBuffer: 8 * 1024 * 1024,
  })
  if (result.error) throw result.error
  return result
}

async function main() {
  const lookup = docker([
    'ps',
    '--filter',
    'name=supabase_db_manjam',
    '--format',
    '{{.Names}}',
  ])
  if (lookup.status !== 0) {
    throw new Error(
      lookup.stderr || 'Unable to inspect the local Supabase database container',
    )
  }

  const container = lookup.stdout.trim().split(/\r?\n/).find(Boolean)
  if (!container) {
    throw new Error(
      'Local Supabase database container supabase_db_manjam is not running',
    )
  }

  const probes = await readFile(probePath, 'utf8')
  const sql = `BEGIN;\n${probes}\nROLLBACK;\n`
  const result = docker(
    [
      'exec',
      '-i',
      container,
      'psql',
      '-U',
      'postgres',
      '-d',
      'postgres',
      '-v',
      'ON_ERROR_STOP=1',
      '-t',
      '-A',
    ],
    sql,
  )
  const output = `${result.stdout}${result.stderr}`

  if (result.status !== 0) {
    throw new Error(output || `psql exited ${result.status}`)
  }

  const cases = [
    ...output.matchAll(/CASE_RESULT\|([^|]+)\|(PASS|FAIL)\|([^\r\n]+)/g),
  ].map((match) => ({
    caseId: match[1],
    status: match[2],
    detail: match[3],
  }))

  if (cases.length === 0) {
    throw new Error(`No operator-authoring-operation cases were reported.\n${output}`)
  }

  const failed = cases.filter((item) => item.status === 'FAIL')
  console.log(
    JSON.stringify(
      {
        fixture: 'local Supabase transaction rolled back',
        caseCount: cases.length,
        passing: cases.length - failed.length,
        failed,
      },
      null,
      2,
    ),
  )

  if (failed.length > 0) {
    throw new Error(`${failed.length} operator-authoring-operation case(s) failed`)
  }
}

main().catch((error: unknown) => {
  console.error(error instanceof Error ? error.stack ?? error.message : String(error))
  process.exitCode = 1
})
