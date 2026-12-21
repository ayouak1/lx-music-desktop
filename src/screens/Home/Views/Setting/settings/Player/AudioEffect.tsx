import { memo, useMemo } from 'react'
import { StyleSheet, View } from 'react-native'

import SubTitle from '../../components/SubTitle'
import CheckBox from '@/components/common/CheckBox'
import { useSettingValue } from '@/store/setting/hook'
import { updateSetting } from '@/core/common'
import { setAudioEffectMode } from '@/plugins/player/utils'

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
  return (
    <SubTitle title="特调空间音效（MoeKoe DSP）">
      <View style={styles.list}>
        {EFFECTS.map(item => <Item id={item.id} name={item.name} key={item.id} />)}
      </View>
    </SubTitle>
  )
})

const styles = StyleSheet.create({
  list: {
    flexDirection: 'row',
    flexWrap: 'wrap',
  },
})
