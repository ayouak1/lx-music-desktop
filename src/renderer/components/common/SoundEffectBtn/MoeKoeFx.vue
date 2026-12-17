<template>
  <div :class="$style.contnet">
    <div class="player__sound_effect_title" :class="$style.header">
      <h3>特调空间音效（MoeKoe DSP）</h3>
      <base-btn min @click="handleSelect('off')">关闭</base-btn>
    </div>
    <div :class="$style.presetList">
      <base-btn
        v-for="item in modes"
        :key="item.id"
        min
        :class="{ [$style.active]: currentMode === item.id }"
        @click="handleSelect(item.id)"
      >
        {{ item.label }}
      </base-btn>
    </div>
  </div>
</template>

<script setup>
import { computed } from '@common/utils/vueTools'
import { setMediaDeviceId } from '@renderer/plugins/player'
import { appSetting, saveMediaDeviceId, updateSetting } from '@renderer/store/setting'

const modes = [
  { id: 'stereo', label: '立体声增强' },
  { id: '8d', label: '8D 环绕' },
  { id: '3d', label: '3D 环绕' },
  { id: 'bass', label: '重低音' },
  { id: 'vocal', label: '清晰人声' },
  { id: 'live', label: '现场' },
]

const currentMode = computed(() => appSetting['player.soundEffect.moekoeFx'] || 'off')

const handleSelect = async(id) => {
  const next = currentMode.value === id && id !== 'off' ? 'off' : id
  if (next !== 'off' && appSetting['player.mediaDeviceId'] != 'default') {
    await setMediaDeviceId('default').catch(_ => _)
    saveMediaDeviceId('default')
  }
  updateSetting({ 'player.soundEffect.moekoeFx': next })
}
</script>

<style lang="less" module>
@import '@renderer/assets/styles/layout.less';

.contnet {
  display: flex;
  flex-direction: column;
  gap: 10px;
}

.header {
  display: flex;
  flex-flow: row nowrap;
  justify-content: space-between;
  align-items: center;
  gap: 10px;
  h3 {
    font-size: 14px;
  }
}

.presetList {
  display: flex;
  flex-flow: row wrap;
  gap: 8px;
}

.active {
  background-color: var(--color-button-background-active);
  color: var(--color-primary-font-active);
}
</style>
