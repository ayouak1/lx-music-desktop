import { memo, useEffect, useMemo, useState } from 'react'
import { StyleSheet, View } from 'react-native'

import SubTitle from '../../components/SubTitle'
import CheckBox from '@/components/common/CheckBox'
import Text from '@/components/common/Text'
import { useSettingValue } from '@/store/setting/hook'
import { updateSetting } from '@/core/common'
import { getAudioEffectDiagnostics, setAudioEffectMode } from '@/plugins/player/utils'

type AudioEffectId = LX.AppSetting['player.audioEffect']

const EFFECTS: Array<{ id: AudioEffectId, name: string }> = [
  { id: 'off', name: '关闭' },
  { id: 'stereo', name: '立体声增强' },
  { id: '8d', name: '8D 环绕' },
  { id: '3d', name: '3D 环绕' },
  { id: 'bass', name: '重低音' },
  { id: 'vocal', name: '清晰人声' },
  { id: 'live', name: '现场' },
]

const Item = ({ id, name }: { id: AudioEffectId, name: string }) => {
  const current = useSettingValue('player.audioEffect')
  const isActive = useMemo(() => (current || 'off') === id, [current, id])
  const handleSelect = () => {
    updateSetting({
      'player.audioEffect': id,
      ...(id !== 'off' ? { 'player.isEnableAudioOffload': false } : {}),
    })
    void setAudioEffectMode(id)
  }
  return <CheckBox marginRight={8} check={isActive} label={name} onChange={handleSelect} need />
}

export default memo(() => {
  const current = useSettingValue('player.audioEffect')
  const [diag, setDiag] = useState('')

  useEffect(() => {
    let alive = true
    const poll = async() => {
      const d = await getAudioEffectDiagnostics()
      if (!alive || !d) return
      setDiag(`DSP状态: mode=${d.mode} | 挂载=${d.tapAttached} | 就绪=${d.tapPrepared} | 处理帧=${d.processCount} | ${d.sampleRate}Hz | err=${d.lastStatus}`)
    }
    void poll()
    const timer = setInterval(() => { void poll() }, 1500)
    return () => {
      alive = false
      clearInterval(timer)
    }
  }, [current])

  return (
    <SubTitle title="特调空间音效（MoeKoe DSP）">
      <View style={styles.list}>
        {EFFECTS.map(item => <Item id={item.id} name={item.name} key={item.id} />)}
      </View>
      {diag ? <Text size={12} style={styles.diag}>{diag}</Text> : null}
    </SubTitle>
  )
})

const styles = StyleSheet.create({
  list: {
    flexDirection: 'row',
    flexWrap: 'wrap',
  },
  diag: {
    marginTop: 6,
    opacity: 0.7,
  },
})
