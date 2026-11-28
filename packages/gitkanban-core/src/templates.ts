import type { Lane } from './types.js'

export type BoardLaneStyle = 'simple' | 'agent'

export interface BoardTemplateInput {
  boardName: string
  ownerLogin: string
  laneStyle: BoardLaneStyle
  createdAt: string
}

export function boardLanes(style: BoardLaneStyle): Lane[] {
  if (style === 'simple') {
    return [
      { id: 'todo', name: 'To do', folder: '1. To do', status: 'todo' },
      { id: 'doing', name: 'Doing', folder: '2. Doing', status: 'doing' },
      { id: 'done', name: 'Done', folder: '3. Done', status: 'done', terminal: true },
    ]
  }
  return [
    { id: 'todo', name: 'To do', folder: '1. To do', status: 'todo' },
    { id: 'in-progress', name: 'In Progress', folder: '2. In Progress', status: 'in-progress' },
    { id: 'in-review', name: 'In Review', folder: '3. In Review', status: 'in-review' },
    { id: 'testing', name: 'Testing', folder: '4. Testing', status: 'testing' },
    { id: 'done', name: 'Done', folder: '5. Done', status: 'done', terminal: true },
  ]
}

export function boardTemplateFiles(input: BoardTemplateInput): Record<string, string> {
  const name = input.boardName.trim()
  const prefix = name.split(/[^\p{L}\p{N}]+/u).filter(Boolean).map((part) => part[0]).join('').toUpperCase() || 'TASK'
  const lanes = boardLanes(input.laneStyle)
  const config = lanes.map((lane) => `  - id: ${lane.id}\n    name: "${lane.name}"\n    folder: "${lane.folder}"\n    status: ${lane.status}${lane.terminal ? '\n    terminal: true' : ''}`).join('\n')
  const escapedLogin = input.ownerLogin.replaceAll('"', '\\"')
  const files: Record<string, string> = {
    'README.md': `---\nconfig: board\nlanes:\n${config}\nusers:\n  - id: "${escapedLogin}"\n    name: "${escapedLogin}"\n    kind: human\n    github: "${escapedLogin}"\npriorities:\n  - id: P0\n    name: Blocker\n  - id: P1\n    name: High\n  - id: P2\n    name: Normal\n  - id: P3\n    name: Low\ntypes: [fix, feature, security, accessibility, performance, testing, release, docs, chore]\ntags: []\nreview_path: review\n---\n\nA GitKittie Tasks board. Cards are Markdown files inside the lane folders below each project.\n\n[Read about boards](https://gitkittie.com/docs#tasks-boards).\n`,
    [`${name}/README.md`]: `---\nconfig: project\nproject: "${name}"\n---\n\n# ${name}\n`,
    [`${name}/${lanes[0].folder}/${prefix}-001-welcome.md`]: `---\nid: ${prefix}-001\ntitle: Welcome to your board\nproject: "${name}"\nstatus: ${lanes[0].status}\npriority: P2\ntype: feature\nassignee: null\ncreated_by: "${escapedLogin}"\ncreated_at: ${input.createdAt}\nupdated_at: ${input.createdAt}\nblocked: false\ndepends_on: []\ntags: []\n---\n\nThis is your first card. Edit it, move it, or create your own tasks.\n`,
  }
  for (const lane of lanes) files[`${name}/${lane.folder}/.gitkeep`] = ''
  return files
}
