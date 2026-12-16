import { useEffect, useRef, useState } from 'react'
import { Terminal } from '@xterm/xterm'
import { FitAddon } from '@xterm/addon-fit'
import '@xterm/xterm/css/xterm.css'
import { targetLabel, type Chat } from './api'

export default function LinuxTerminal({ chat, onClose }: { chat: Chat; onClose: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null)
  const box = useRef<HTMLDivElement>(null)
  const [attempt, setAttempt] = useState(0)
  const [state, setState] = useState('Подключение…')
  const [connected, setConnected] = useState(false)
  useEffect(() => { dialog.current?.showModal() }, [])
  useEffect(() => {
    if (!box.current) return
    const terminal = new Terminal({
      cursorBlink: true,
      convertEol: false,
      fontFamily: 'monospace',
      fontSize: 14,
      scrollback: 1000,
      allowProposedApi: false,
      theme: { background: '#0a1531', foreground: '#e5efff', cursor: '#8db7ff' },
    })
    const fit = new FitAddon()
    terminal.loadAddon(fit)
    terminal.open(box.current)
    fit.fit()
    setState('Подключение…')
    setConnected(false)
    const scheme = location.protocol === 'https:' ? 'wss:' : 'ws:'
    const socket = new WebSocket(`${scheme}//${location.host}/api/v1/chats/${chat.id}/terminal`)
    socket.binaryType = 'arraybuffer'
    const resize = () => {
      fit.fit()
      if (socket.readyState === WebSocket.OPEN) socket.send(JSON.stringify({
        type: 'resize', rows: Math.min(terminal.rows, 200), cols: Math.min(terminal.cols, 400),
      }))
    }
    const observer = new ResizeObserver(resize)
    observer.observe(box.current)
    const encoder = new TextEncoder()
    const input = terminal.onData(data => {
      if (socket.readyState === WebSocket.OPEN && socket.bufferedAmount < 256 * 1024) {
        const bytes = encoder.encode(data)
        for (let offset = 0; offset < bytes.length && socket.bufferedAmount < 256 * 1024; offset += 16384) {
          socket.send(bytes.subarray(offset, offset + 16384))
        }
      }
    })
    let disposed = false
    socket.onopen = () => { setConnected(true); setState('Подключено'); resize(); terminal.focus() }
    // Bound the client-side rendering queue, even when a command floods the terminal.
    let pending = 0
    socket.onmessage = event => {
      if (!(event.data instanceof ArrayBuffer)) return
      const bytes = new Uint8Array(event.data)
      pending += bytes.byteLength
      if (pending > 1024 * 1024) { socket.close(); return }
      terminal.write(bytes, () => { pending -= bytes.byteLength })
    }
    socket.onerror = () => { if (!disposed) setState('Не удалось подключиться. Проверьте доступность окружения или закройте другой терминал этого дистрибутива.') }
    socket.onclose = event => {
      if (!disposed) {
        setConnected(false)
        setState(previous => previous.startsWith('Не удалось') ? previous : event.reason || 'Сеанс завершён. Можно подключиться снова.')
      }
    }
    return () => {
      disposed = true
      observer.disconnect()
      input.dispose()
      socket.onopen = socket.onmessage = socket.onerror = socket.onclose = null
      socket.close()
      terminal.dispose()
    }
  }, [chat.id, attempt])

  return <dialog className="terminal-dialog" ref={dialog} onClose={onClose} aria-label={'Терминал ' + targetLabel(chat)}>
    <div className="terminal-heading">
      <div><h2>{targetLabel(chat)} — терминал</h2><p className="sub" role="status">{state}</p></div>
      <div className="terminal-actions">
        {!connected && <button type="button" className="small-btn" disabled={state === 'Подключение…'} onClick={() => setAttempt(value => value + 1)}>Подключить снова</button>}
        <button type="button" className="small-btn" onClick={() => dialog.current?.close()}>Закрыть</button>
      </div>
    </div>
    <div className="terminal-screen" ref={box} />
    <p className="sub terminal-note">Рабочая папка /home/lab. Доступна локальная loopback-сеть. Файлы временные и удаляются при остановке контейнера, в том числе через 30 минут без подключений.</p>
  </dialog>
}
