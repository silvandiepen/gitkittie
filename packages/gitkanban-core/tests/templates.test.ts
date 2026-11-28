import { describe, expect, it } from 'vitest'
import { boardTemplateFiles } from '../src/index.js'

describe('board templates', () => {
  it('creates the simple board shape and welcome card', () => {
    const files = boardTemplateFiles({ boardName: 'My Tasks', ownerLogin: 'sil', laneStyle: 'simple', createdAt: '2026-11-28T00:00:00Z' })
    expect(Object.keys(files).sort()).toEqual([
      'My Tasks/1. To do/.gitkeep',
      'My Tasks/1. To do/MT-001-welcome.md',
      'My Tasks/2. Doing/.gitkeep',
      'My Tasks/3. Done/.gitkeep',
      'My Tasks/README.md',
      'README.md',
    ])
    expect(files['README.md']).toContain('config: board')
    expect(files['My Tasks/README.md']).toContain('config: project')
    expect(files['My Tasks/1. To do/MT-001-welcome.md']).toContain('title: Welcome to your board')
  })

  it('creates the five contract lanes for the agent workflow', () => {
    const files = boardTemplateFiles({ boardName: 'Tasks', ownerLogin: 'sil', laneStyle: 'agent', createdAt: '2026-11-28T00:00:00Z' })
    expect(Object.keys(files).filter((path) => path.endsWith('.gitkeep'))).toHaveLength(5)
    expect(files['Tasks/1. To do/T-001-welcome.md']).toContain('status: todo')
  })
})
