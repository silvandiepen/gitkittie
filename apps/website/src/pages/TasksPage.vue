<script setup lang="ts">
/** Workflow-led product page for GitKittie Tasks. */
import MarketingLayout from '@/components/MarketingLayout.vue'
import ProductHero from '@/components/ProductHero.vue'
import ClosingBand from '@/components/ClosingBand.vue'
import ArlezSupport from '@/components/ArlezSupport.vue'
import type { Shot } from '@/lib/content'
import { usePageMeta } from '@/lib/usePageMeta'
import { tasksMacAppStoreUrl, tasksAppStoreUrl } from '@/links'
import { useContent } from '@/i18n'

interface TasksContent {
  meta: { title: string; description: string }
  hero: { badge: string; title: string; subtitle: string; download: string; downloadIos: string; shot: Shot }
  files: { eyebrow: string; title: string; text: string; fileLabel: string; formatLabel: string; after: string; folder: string; file: string; caption: string; boardLabel: string; cardId: string; cardTitle: string; statusLabel: string }
  agents: { eyebrow: string; title: string; text: string; flow: string[]; flowNote: string; reviewsEyebrow: string; reviewsTitle: string; reviewsText: string; reviewWindow: string; reviewWaiting: string; checkLabel: string; decision: string; notification: string; cliEyebrow: string; cliTitle: string; cliText: string; cliExampleLabel: string; cliList: string; updatesEyebrow: string; updatesTitle: string; updatesText: string; updateOne: string; updateTwo: string; updateThree: string; justNow: string; minutesAgo: string; moreMinutesAgo: string }
  capture: { eyebrow: string; title: string; text: string; inputLabel: string; markLabel: string; taskStatus: string; taskTitle: string; taskNote: string; note: string }
  mac: { eyebrow: string; title: string; text: string; taskAlt: string; taskCaption: string; calendarTitle: string; calendarText: string; calendarNote: string; listTitle: string; listText: string; listAlt: string }
  setup: { eyebrow: string; title: string; text: string; steps: Array<{ title: string; text: string }>; note: string }
  reference: { eyebrow: string; title: string; items: Array<{ title: string; text: string }> }
  cta: { eyebrow: string; title: string; subtitle: string; download: string; downloadIos: string; support: string }
}

const t = useContent<TasksContent>('tasks')
usePageMeta({ title: t.meta.title, description: t.meta.description })
const taskShot = '/screenshots/tasks/mac-task-dark.webp'
const listShot = '/screenshots/tasks/mac-list-dark.webp'
</script>

<template>
  <MarketingLayout>
    <div class="mkt product tasks-story" data-app="tasks">
      <ProductHero app="tasks" :badge="t.hero.badge" :title="t.hero.title" :subtitle="t.hero.subtitle" mark-title="GitKittie Tasks" :shot="t.hero.shot">
        <a :href="tasksMacAppStoreUrl" class="mkt__btn" target="_blank" rel="noopener">{{ t.hero.download }}</a>
        <a :href="tasksAppStoreUrl" class="mkt__btn mkt__btn--ghost" target="_blank" rel="noopener">{{ t.hero.downloadIos }}</a>
      </ProductHero>

      <section class="mkt__band mkt__band--paper">
        <div class="mkt__container tasks-story__files">
          <div class="tasks-story__copy"><span class="mkt__eyebrow">{{ t.files.eyebrow }}</span><h2 class="mkt__display-s">{{ t.files.title }}</h2><p class="mkt__body">{{ t.files.text }}</p></div>
          <figure class="tasks-story__file-demo" :aria-label="t.files.caption">
            <div class="tasks-story__demo-head"><span>{{ t.files.fileLabel }}</span><span>{{ t.files.formatLabel }}</span></div>
            <div class="tasks-story__demo-body">
              <div class="tasks-story__folder" aria-hidden="true"><span>1. To do</span><span class="tasks-story__folder-item">{{ t.files.file }}</span><span>{{ t.files.folder }}</span></div>
              <pre><code>---
id: GITKITTIE-071
title: Give the Tasks landing page a workflow-led structure
status: todo
---</code></pre>
              <div class="tasks-story__card-preview"><span>{{ t.files.boardLabel }}</span><article><small>{{ t.files.cardId }}</small><strong>{{ t.files.cardTitle }}</strong><span>{{ t.files.statusLabel }}</span></article></div>
              <div class="tasks-story__move" aria-hidden="true">{{ t.files.after }}</div>
            </div>
            <figcaption>{{ t.files.caption }}</figcaption>
          </figure>
        </div>
      </section>

      <section class="mkt__band mkt__band--surface">
        <div class="mkt__container tasks-story__agents">
          <header class="tasks-story__section-head"><span class="mkt__eyebrow">{{ t.agents.eyebrow }}</span><h2 class="mkt__display-s">{{ t.agents.title }}</h2><p class="mkt__body">{{ t.agents.text }}</p></header>
          <div class="tasks-story__agent-flow" role="img" :aria-label="t.agents.flow.join('. ')">
            <div v-for="(step, index) in t.agents.flow" :key="step" class="tasks-story__agent-step"><span class="tasks-story__step-number">0{{ index + 1 }}</span><strong>{{ step }}</strong></div>
          </div>
          <p class="tasks-story__illustration-note">{{ t.agents.flowNote }}</p>

          <div class="tasks-story__review">
            <div class="tasks-story__copy"><span class="mkt__eyebrow">{{ t.agents.reviewsEyebrow }}</span><h3>{{ t.agents.reviewsTitle }}</h3><p class="mkt__body">{{ t.agents.reviewsText }}</p></div>
            <div class="tasks-story__review-demo" role="img" :aria-label="`${t.agents.reviewWindow}. ${t.agents.checkLabel}. ${t.agents.decision}`">
              <div class="tasks-story__demo-head"><span>{{ t.agents.reviewWindow }}</span><span>{{ t.agents.reviewWaiting }}</span></div>
              <div class="tasks-story__review-content"><div class="tasks-story__browser-bar"><span></span><span></span><span></span><code>{{ t.agents.checkLabel }}</code></div><div class="tasks-story__browser-page"><span class="tasks-story__browser-rule"></span><span class="tasks-story__browser-rule tasks-story__browser-rule--short"></span><span class="tasks-story__browser-button"></span></div><div class="tasks-story__review-decision">{{ t.agents.decision }}</div></div>
              <p>{{ t.agents.notification }}</p>
            </div>
          </div>

          <div class="tasks-story__agent-tools"><div><span class="mkt__eyebrow">{{ t.agents.cliEyebrow }}</span><h3>{{ t.agents.cliTitle }}</h3><p class="mkt__body">{{ t.agents.cliText }}</p></div><pre class="tasks-story__terminal" :aria-label="t.agents.cliExampleLabel"><code>{{ t.agents.cliList }}</code></pre></div>

          <div class="tasks-story__updates"><div class="tasks-story__copy"><span class="mkt__eyebrow">{{ t.agents.updatesEyebrow }}</span><h3>{{ t.agents.updatesTitle }}</h3><p class="mkt__body">{{ t.agents.updatesText }}</p></div><div class="tasks-story__update-demo" role="img" :aria-label="t.agents.updatesText"><div><span>GITKITTIE-071</span><strong>{{ t.agents.updateOne }}</strong><time>{{ t.agents.justNow }}</time></div><div><span>GITKITTIE-064</span><strong>{{ t.agents.updateTwo }}</strong><time>{{ t.agents.minutesAgo }}</time></div><div><span>GITKITTIE-059</span><strong>{{ t.agents.updateThree }}</strong><time>{{ t.agents.moreMinutesAgo }}</time></div></div></div>
        </div>
      </section>

      <section class="mkt__band mkt__band--paper">
        <div class="mkt__container tasks-story__capture"><header class="tasks-story__section-head"><span class="mkt__eyebrow">{{ t.capture.eyebrow }}</span><h2 class="mkt__display-s">{{ t.capture.title }}</h2><p class="mkt__body">{{ t.capture.text }}</p></header>
          <div class="tasks-story__capture-flow" role="img" :aria-label="`${t.capture.inputLabel}. ${t.capture.markLabel}. ${t.capture.taskTitle}. ${t.capture.taskNote}`"><div class="tasks-story__capture-source"><span class="tasks-story__capture-mark" aria-hidden="true">↗</span><strong>{{ t.capture.inputLabel }}</strong></div><span class="tasks-story__capture-arrow" aria-hidden="true">→</span><div class="tasks-story__capture-markup"><span class="tasks-story__capture-outline" aria-hidden="true"></span><strong>{{ t.capture.markLabel }}</strong></div><span class="tasks-story__capture-arrow" aria-hidden="true">→</span><div class="tasks-story__capture-task"><span>{{ t.capture.taskStatus }}</span><strong>{{ t.capture.taskTitle }}</strong><small>{{ t.capture.taskNote }}</small></div></div>
          <p class="tasks-story__illustration-note">{{ t.capture.note }}</p>
        </div>
      </section>

      <section class="mkt__band mkt__band--surface">
        <div class="mkt__container tasks-story__mac"><div class="tasks-story__mac-copy"><span class="mkt__eyebrow">{{ t.mac.eyebrow }}</span><h2 class="mkt__display-s">{{ t.mac.title }}</h2><p class="mkt__body">{{ t.mac.text }}</p></div>
          <figure class="tasks-story__mac-shot"><img :src="taskShot" :alt="t.mac.taskAlt" loading="lazy"><figcaption>{{ t.mac.taskCaption }}</figcaption></figure>
          <div class="tasks-story__mac-views"><figure><img :src="listShot" :alt="t.mac.listAlt" loading="lazy"><figcaption><strong>{{ t.mac.listTitle }}</strong>{{ t.mac.listText }}</figcaption></figure>
            <div class="tasks-story__calendar" role="img" :aria-label="`${t.mac.calendarTitle}. ${t.mac.calendarText}`"><div class="tasks-story__calendar-head"><strong>{{ t.mac.calendarTitle }}</strong><span aria-hidden="true">‹ &nbsp; ›</span></div><div class="tasks-story__calendar-grid"><span v-for="day in 14" :key="day" :class="{ 'has-task': [4, 8, 12].includes(day) }">{{ day }}</span></div><p>{{ t.mac.calendarText }}</p></div>
          </div><p class="tasks-story__illustration-note">{{ t.mac.calendarNote }}</p>
        </div>
      </section>

      <section class="mkt__band mkt__band--paper"><div class="mkt__container tasks-story__setup"><header class="tasks-story__section-head"><span class="mkt__eyebrow">{{ t.setup.eyebrow }}</span><h2 class="mkt__display-s">{{ t.setup.title }}</h2><p class="mkt__body">{{ t.setup.text }}</p></header>
        <ol class="tasks-story__setup-list"><li v-for="(step, index) in t.setup.steps" :key="step.title"><span class="tasks-story__step-number">0{{ index + 1 }}</span><div><h3>{{ step.title }}</h3><p>{{ step.text }}</p></div></li></ol><p class="tasks-story__setup-note">{{ t.setup.note }}</p>
      </div></section>

      <section class="mkt__band mkt__band--surface"><div class="mkt__container tasks-story__reference"><header class="tasks-story__section-head"><span class="mkt__eyebrow">{{ t.reference.eyebrow }}</span><h2 class="mkt__display-s">{{ t.reference.title }}</h2></header><dl class="tasks-story__reference-list"><div v-for="item in t.reference.items" :key="item.title"><dt>{{ item.title }}</dt><dd>{{ item.text }}</dd></div></dl></div></section>

      <ClosingBand :eyebrow="t.cta.eyebrow" :title="t.cta.title" :subtitle="t.cta.subtitle"><a :href="tasksMacAppStoreUrl" class="mkt__btn mkt__btn--inverse" target="_blank" rel="noopener">{{ t.cta.download }}</a><a :href="tasksAppStoreUrl" class="mkt__btn mkt__btn--ghost" target="_blank" rel="noopener">{{ t.cta.downloadIos }}</a><ArlezSupport :label="t.cta.support" /></ClosingBand>
    </div>
  </MarketingLayout>
</template>

<style lang="scss">
.tasks-story {
  &__files, &__agents, &__capture, &__mac, &__setup, &__reference { padding-top: clamp(var(--space-xl), 8vw, var(--space-xxl)); padding-bottom: clamp(var(--space-xl), 8vw, var(--space-xxl)); }
  &__files { display: grid; grid-template-columns: minmax(0, .8fr) minmax(0, 1.2fr); align-items: center; gap: var(--space-xl); }
  &__copy, &__section-head { display: flex; flex-direction: column; gap: var(--space); }
  &__section-head { max-width: 64ch; margin-bottom: clamp(var(--space-l), 6vw, var(--space-xl)); }
  &__file-demo, &__review-demo, &__terminal, &__update-demo, &__capture-flow, &__calendar { background: var(--surface); border: var(--border-width) solid var(--color-rule); border-radius: var(--radius-panel); overflow: hidden; }
  &__demo-head, &__calendar-head { display: flex; align-items: center; justify-content: space-between; gap: var(--space); padding: var(--space) var(--space-l); border-bottom: var(--border-width) solid var(--color-rule); font-size: var(--font-size-xs); color: var(--color-muted); }
  &__demo-body { display: grid; grid-template-columns: minmax(0, .7fr) minmax(0, 1.3fr) minmax(0, 1fr); gap: var(--space); padding: var(--space-l); }
  &__card-preview { display: flex; flex-direction: column; gap: var(--space-s); font-size: var(--font-size-xs); color: var(--color-muted); }
  &__card-preview article { display: flex; flex-direction: column; gap: var(--space-s); align-items: flex-start; padding: var(--space); background: var(--surface-raised); border-radius: var(--border-radius); color: var(--color-foreground); }
  &__card-preview small, &__card-preview article > span { color: var(--color-muted); font-size: var(--font-size-xs); }
  &__card-preview strong { font-size: var(--font-size-s); font-weight: var(--font-weight-medium); }
  &__folder { display: flex; flex-direction: column; gap: var(--space-s); font-size: var(--font-size-s); }
  &__folder-item { margin-left: var(--space); padding: var(--space-s); background: var(--color-accent-tint); border-radius: var(--border-radius); color: var(--accent-legible); }
  &__file-demo pre, &__terminal { white-space: pre-wrap; overflow-wrap: anywhere; font: var(--font-size-xs)/1.7 var(--font-family-mono); color: var(--color-muted); }
  &__move { grid-column: 1 / -1; padding-top: var(--space); border-top: var(--border-width) solid var(--color-rule); font-size: var(--font-size-s); color: var(--accent-legible); }
  &__file-demo figcaption, &__mac-shot figcaption { padding: 0 var(--space-l) var(--space-l); color: var(--color-muted); font-size: var(--font-size-xs); }
  &__agent-flow { display: grid; grid-template-columns: repeat(4, 1fr); gap: var(--space); }
  &__agent-step { display: flex; flex-direction: column; gap: var(--space); min-height: 9rem; padding: var(--space-l) 0 0; border-top: var(--border-width) solid var(--color-rule); }
  &__step-number { font-family: var(--font-family-mono); color: var(--accent-legible); font-size: var(--font-size-s); }
  &__illustration-note { margin-top: var(--space); color: var(--color-muted); font-size: var(--font-size-xs); }
  &__review, &__updates { display: grid; grid-template-columns: minmax(0, .8fr) minmax(0, 1.2fr); gap: var(--space-xl); align-items: center; margin-top: clamp(var(--space-xl), 8vw, var(--space-xxl)); }
  &__review-content { display: grid; grid-template-columns: 1fr 1.2fr; min-height: var(--space-xxl); }
  &__browser-bar { grid-column: 1 / -1; display: flex; align-items: center; gap: var(--space-s); padding: var(--space-s) var(--space); background: var(--surface-sunken); font-size: var(--font-size-xs); }
  &__browser-bar > span { width: var(--space-s); aspect-ratio: 1; border-radius: 50%; background: var(--color-muted); }
  &__browser-bar code { margin-left: var(--space); color: var(--color-muted); }
  &__browser-page { display: flex; flex-direction: column; gap: var(--space); justify-content: center; padding: var(--space-l); }
  &__browser-rule, &__browser-button { height: var(--space-s); background: var(--color-border); border-radius: var(--border-radius-s); }
  &__browser-rule--short { width: 60%; }
  &__browser-button { width: 40%; height: var(--space); background: var(--color-accent); }
  &__review-decision { display: grid; place-items: center; padding: var(--space); background: var(--surface-sunken); text-align: center; font-size: var(--font-size-s); }
  &__review-demo > p { padding: var(--space); color: var(--color-muted); font-size: var(--font-size-xs); }
  &__agent-tools { display: grid; grid-template-columns: 1fr 1fr; gap: var(--space-xl); align-items: center; margin-top: clamp(var(--space-xl), 8vw, var(--space-xxl)); }
  &__terminal { padding: var(--space-l); background: var(--color-dark); color: var(--color-light); }
  &__update-demo { display: flex; flex-direction: column; padding: 0 var(--space-l); }
  &__update-demo > div { display: grid; grid-template-columns: 1fr auto; gap: var(--space-s) var(--space); padding: var(--space) 0; border-bottom: var(--border-width) solid var(--color-rule); }
  &__update-demo > div:last-child { border-bottom: 0; }
  &__update-demo span, &__update-demo time { color: var(--color-muted); font-size: var(--font-size-xs); }
  &__update-demo strong { font-size: var(--font-size-s); font-weight: var(--font-weight-medium); }
  &__capture-flow { display: grid; grid-template-columns: 1fr auto 1fr auto 1.3fr; align-items: center; gap: var(--space); padding: clamp(var(--space), 4vw, var(--space-xl)); }
  &__capture-source, &__capture-markup { position: relative; display: grid; place-items: center; gap: var(--space); min-height: 13rem; border-radius: var(--border-radius-l); background: var(--surface-sunken); }
  &__capture-mark { display: grid; place-items: center; width: var(--space-xxl); aspect-ratio: 1; border-radius: 50%; background: var(--surface); font-size: var(--font-size-xxl); }
  &__capture-outline { position: absolute; inset: 20%; border: var(--border-width) solid var(--color-accent); border-radius: var(--border-radius); }
  &__capture-arrow { color: var(--accent-legible); font-size: var(--font-size-xl); }
  &__capture-task { display: flex; flex-direction: column; gap: var(--space-s); padding: var(--space-l); background: var(--surface); border-radius: var(--radius-panel); }
  &__capture-task span, &__capture-task small { color: var(--color-muted); font-size: var(--font-size-xs); }
  &__mac-copy { max-width: 64ch; display: flex; flex-direction: column; gap: var(--space); margin-bottom: var(--space-xl); }
  &__mac-shot { overflow: hidden; border-radius: var(--radius-panel); background: var(--surface-raised); }
  &__mac-shot img, &__mac-views img { width: 100%; height: auto; }
  &__mac-shot figcaption { padding-top: var(--space); }
  &__mac-views { display: grid; grid-template-columns: 1.2fr .8fr; gap: var(--space-xl); align-items: start; margin-top: var(--space-xl); }
  &__mac-views figure { overflow: hidden; border-radius: var(--radius-panel); background: var(--surface-raised); }
  &__mac-views figcaption { display: flex; flex-direction: column; gap: var(--space-s); padding: var(--space); color: var(--color-muted); font-size: var(--font-size-s); }
  &__mac-views figcaption strong { color: var(--color-foreground); }
  &__calendar { padding-bottom: var(--space-l); }
  &__calendar > strong, &__calendar > p { display: block; margin: var(--space) var(--space-l) 0; }
  &__calendar > p { color: var(--color-muted); font-size: var(--font-size-s); }
  &__calendar-grid { display: grid; grid-template-columns: repeat(7, 1fr); gap: var(--space-s); padding: var(--space); }
  &__calendar-grid span { display: grid; place-items: center; aspect-ratio: 1; border-radius: var(--border-radius); color: var(--color-muted); font-size: var(--font-size-xs); }
  &__calendar-grid .has-task { background: var(--color-accent-tint); color: var(--accent-legible); }
  &__setup-list { display: grid; grid-template-columns: repeat(3, 1fr); gap: var(--space-xl); }
  &__setup-list li { display: flex; gap: var(--space); align-items: flex-start; }
  &__setup-list h3 { font-size: var(--font-size-m); }
  &__setup-list p, &__setup-note { margin-top: var(--space-s); color: var(--color-muted); font-size: var(--font-size-s); }
  &__setup-note { margin-top: var(--space-xl); padding-top: var(--space); border-top: var(--border-width) solid var(--color-rule); }
  &__reference-list { display: grid; grid-template-columns: 1fr 1fr; gap: 0 var(--space-xl); }
  &__reference-list > div { display: grid; grid-template-columns: minmax(8rem, .7fr) 1.3fr; gap: var(--space); padding: var(--space) 0; border-top: var(--border-width) solid var(--color-rule); }
  &__reference-list dt { font-weight: var(--font-weight-medium); }
  &__reference-list dd { color: var(--color-muted); font-size: var(--font-size-s); }
  @media (max-width: 720px) {
    &__files, &__review, &__agent-tools, &__updates, &__mac-views { grid-template-columns: 1fr; }
    &__agent-flow, &__setup-list { grid-template-columns: 1fr 1fr; }
    &__capture-flow { grid-template-columns: 1fr; }
    &__capture-arrow { transform: rotate(90deg); justify-self: center; }
    &__capture-source, &__capture-markup { min-height: 8rem; }
    &__reference-list { grid-template-columns: 1fr; }
    &__demo-body { grid-template-columns: 1fr; }
    &__move { grid-column: auto; }
  }
  @media (max-width: 420px) {
    &__agent-flow, &__setup-list { grid-template-columns: 1fr; }
    &__agent-step { min-height: auto; }
    &__reference-list > div { grid-template-columns: 1fr; gap: var(--space-s); }
  }
}
</style>
