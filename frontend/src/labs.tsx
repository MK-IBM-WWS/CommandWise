import { useEffect, useState } from 'react'
import { api, errorText, targetLabel } from './api'

type LabStatus = {
  distribution: string
  state: 'running' | 'stopped'
  connected: boolean
}

export function LabSettings() {
  const [items, setItems] = useState<LabStatus[]>([])
  const [busy, setBusy] = useState(false)
  const [notice, setNotice] = useState('')
  const [error, setError] = useState('')
  async function load(signal?: AbortSignal) {
    const response = await api<{ items: LabStatus[] }>('/labs', { signal })
    setItems(response.items)
  }
  useEffect(() => {
    const controller = new AbortController()
    setBusy(true)
    void load(controller.signal).catch(err => {
      if (!controller.signal.aborted) setError(errorText(err))
    }).finally(() => { if (!controller.signal.aborted) setBusy(false) })
    return () => controller.abort()
  }, [])
  async function reset(item: LabStatus) {
    if (!window.confirm(`Пересоздать ${targetLabel(item)}? Все файлы и процессы этого окружения будут удалены.`)) return
    setBusy(true)
    setNotice('')
    setError('')
    try {
      await api('/labs/' + item.distribution + '/reset', { method: 'POST' })
      await load()
      setNotice(`${targetLabel(item)} готов к новому запуску.`)
    } catch (err) { setError(errorText(err)) }
    finally { setBusy(false) }
  }
  return <section className="lab-settings">
    <h3>Linux-окружения</h3>
    <p className="sub">Отдельное окружение каждого дистрибутива для ваших чатов. Пересоздание удаляет файлы и останавливает процессы.</p>
    {items.map(item => <div className="lab-row" key={item.distribution}>
      <div><strong>{targetLabel(item)}</strong><small>{item.connected ? 'Терминал открыт' : item.state === 'running' ? 'Работает' : 'Готов к запуску'}</small></div>
      <button className="small-btn" type="button" disabled={busy} onClick={() => void reset(item)}>Пересоздать</button>
    </div>)}
    {busy && <p role="status" className="sub">Подготавливаем окружения…</p>}
    {error && <p role="alert" className="notice error">{error}</p>}
    {notice && <p role="status" className="sub">{notice}</p>}
    {!busy && <button className="small-btn" type="button" onClick={() => {
      setBusy(true); setError(''); void load().catch(err => setError(errorText(err))).finally(() => setBusy(false))
    }}>Обновить состояние</button>}
  </section>
}

