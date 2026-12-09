<script setup lang="ts">
import { ref, watch } from 'vue'

/**
 * 两台设备之间的局域网加密连线。每次 pulse 变化发出一个光学冰蓝数据包；
 * 桌面横向、窄屏纵向；减弱动态效果时仅在连线中段轻柔亮起。
 */
const props = defineProps<{
  pulse: number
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
    }, 850)
  },
)
</script>

<template>
  <div class="wire" :class="[`wire--${tone ?? 'signal'}`, { 'is-streaming': streaming }]" aria-hidden="true">
    <span class="wire__line"></span>
    <span v-for="p in packets" :key="p.id" class="wire__run" :class="[`is-${p.dir}`, `tone-${p.tone}`]"><i></i></span>
    <span class="wire__label">{{ label ?? '局域网直连' }}</span>
  </div>
</template>

<style scoped>
.wire {
  --c: var(--accent);
  position: relative;
  display: grid;
  place-items: center;
  min-width: 0;
  min-height: 0;
}

.wire--remote {
  --c: var(--accent-ice);
}

.wire__line {
  position: absolute;
  inset: 50% 0 auto;
  height: 1.5px;
  background: repeating-linear-gradient(90deg, var(--line-strong) 0 4px, transparent 4px 8px);
}

.wire.is-streaming .wire__line {
  background: repeating-linear-gradient(90deg, var(--c) 0 4px, transparent 4px 8px);
  background-size: 16px 1.5px;

  @media (prefers-reduced-motion: no-preference) {
    animation: march 0.52s linear infinite;
  }
}

@keyframes march {
  to {
    background-position: 16px 0;
  }
}

.wire__label {
  position: relative;
  max-width: 68px;
  padding: 3px 7px;
  border: 1px solid var(--line);
  border-radius: 999px;
  background: var(--stage);
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.625rem;
  line-height: 1.3;
  text-align: center;
  box-shadow: 0 1px 3px rgb(15 23 42 / 5%);
}

.wire__run {
  position: absolute;
  inset: 50% 0 auto;
  height: 0;
}

.wire__run i {
  position: absolute;
  left: 0;
  top: -3.5px;
  width: 22px;
  height: 7px;
  margin-left: -11px;
  border-radius: 999px;
  background: linear-gradient(90deg, var(--accent-ice), var(--accent));
  box-shadow: 0 0 10px 1px var(--accent-glow);
}

.wire__run.tone-remote i {
  background: linear-gradient(90deg, var(--accent), var(--accent-ice));
}

@media (prefers-reduced-motion: no-preference) {
  .wire__run {
    animation: run-x 0.72s var(--ease-out) forwards;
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
    opacity: 0.15;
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

@media (max-width: 860px) {
  .wire__line {
    inset: 0 auto 0 50%;
    width: 1.5px;
    height: auto;
    background: repeating-linear-gradient(180deg, var(--line-strong) 0 4px, transparent 4px 8px);
  }

  .wire.is-streaming .wire__line {
    background: repeating-linear-gradient(180deg, var(--c) 0 4px, transparent 4px 8px);
    background-size: 1.5px 16px;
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
    left: -3.5px;
    top: 0;
    width: 7px;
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
    opacity: 0.15;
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
