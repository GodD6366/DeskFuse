<script setup lang="ts">
import { ref, watch } from 'vue'

/**
 * 两台设备之间的「局域网直连」连线。每次 pulse 变化发出一个数据包。
 * 桌面横向，窄屏纵向；减弱动态效果时数据包不移动，只在连线上短暂亮起。
 */
const props = defineProps<{
  pulse: number
  /** 数据包方向：从左（上）到右（下）为 forward */
  direction?: 'forward' | 'back'
  tone?: 'signal' | 'remote'
  label?: string
  streaming?: boolean
}>()

const packets = ref<{ id: number; dir: string; tone: string }[]>([])
let id = 0

watch(
  () => props.pulse,
  () => {
    const pid = ++id
    packets.value.push({ id: pid, dir: props.direction ?? 'forward', tone: props.tone ?? 'signal' })
    setTimeout(() => {
      packets.value = packets.value.filter((p) => p.id !== pid)
    }, 900)
  },
)
</script>

<template>
  <div class="wire" :class="[`wire--${tone ?? 'signal'}`, { 'is-streaming': streaming }]" aria-hidden="true">
    <span class="wire__line"></span>
    <span v-for="p in packets" :key="p.id" class="wire__run" :class="[`is-${p.dir}`, `tone-${p.tone}`]"><i></i></span>
    <span class="wire__label">{{ label ?? 'LAN · E2E' }}</span>
  </div>
</template>

<style scoped>
.wire {
  --c: var(--signal);
  position: relative;
  display: grid;
  place-items: center;
  min-width: 0;
  min-height: 0;
}

.wire--remote {
  --c: var(--remote);
}

.wire__line {
  position: absolute;
  inset: 50% 0 auto;
  height: 1px;
  background: repeating-linear-gradient(90deg, var(--line-2) 0 4px, transparent 4px 8px);
}

.wire.is-streaming .wire__line {
  background: repeating-linear-gradient(90deg, var(--c) 0 4px, transparent 4px 8px);
  background-size: 16px 1px;

  @media (prefers-reduced-motion: no-preference) {
    animation: march 0.5s linear infinite;
  }
}

@keyframes march {
  to {
    background-position: 16px 0;
  }
}

.wire__label {
  position: relative;
  padding: 2px 6px;
  border-radius: 4px;
  background: var(--bg);
  color: var(--text-3);
  font-family: var(--font-mono);
  max-width: 68px;
  font-size: 0.625rem;
  line-height: 1.4;
  text-align: center;
}

.wire__run {
  position: absolute;
  inset: 50% 0 auto;
  height: 0;
}

.wire__run i {
  position: absolute;
  left: 0;
  top: -4px;
  width: 22px;
  height: 8px;
  margin-left: -11px;
  border-radius: 8px;
  background: var(--signal);
  box-shadow: 0 0 14px 3px rgb(200 255 46 / 60%);
}

.wire__run.tone-remote i {
  background: var(--remote);
  box-shadow: 0 0 14px 3px rgb(255 174 61 / 60%);
}

@media (prefers-reduced-motion: no-preference) {
  .wire__run {
    animation: run-x 0.75s var(--ease-out) forwards;
  }

  .wire__run.is-back {
    animation-direction: reverse;
    animation-timing-function: cubic-bezier(0.7, 0, 0.84, 0);
  }
}

@media (prefers-reduced-motion: reduce) {
  .wire__run {
    inset: 50% 50% auto;
  }
}

@keyframes run-x {
  from {
    opacity: 0.2;
    translate: 0 0;
  }
  20% {
    opacity: 1;
  }
  to {
    opacity: 1;
    translate: 100% 0;
  }
}

/* 窄屏：设备上下排列，连线纵向 */
@media (max-width: 860px) {
  .wire__line {
    inset: 0 auto 0 50%;
    width: 1px;
    height: auto;
    background: repeating-linear-gradient(180deg, var(--line-2) 0 4px, transparent 4px 8px);
  }

  .wire.is-streaming .wire__line {
    background: repeating-linear-gradient(180deg, var(--c) 0 4px, transparent 4px 8px);
    background-size: 1px 16px;
  }

  .wire__label {
    max-width: none;
  }

  .wire__run {
    inset: 0 auto 0 50%;
    width: 0;
    height: auto;
  }

  .wire__run i {
    left: -4px;
    top: 0;
    width: 8px;
    height: 22px;
    margin: -11px 0 0;
  }

  @media (prefers-reduced-motion: no-preference) {
    .wire__run {
      animation-name: run-y;
    }
  }
}

@keyframes run-y {
  from {
    opacity: 0.2;
    translate: 0 0;
  }
  20% {
    opacity: 1;
  }
  to {
    opacity: 1;
    translate: 0 100%;
  }
}
</style>
