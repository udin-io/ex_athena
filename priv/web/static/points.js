// The points list in the browser: the bar beside a selection, and going back to
// the words a point came from. Used by the root layout's LiveSocket.
//
// A point is found again by its words, never by where they stood in the page, so
// both directions read a reply the same way: the text of its `.msg-body` blocks,
// with each run of white space as one space.

const REPLY = "[data-reply-id]"
const SHOWN_MS = 6000
const NOTE_MS = 1500

// The reply's characters, each with the text node and offset it came from.
// Path links add a "↓" the reply never held, so it is left out.
function readReply(reply) {
  const chars = []
  const space = (node, offset) => {
    if (chars.length > 0 && chars[chars.length - 1].ch !== " ") chars.push({ch: " ", node, offset})
  }

  for (const body of reply.querySelectorAll(".msg-body")) {
    const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT)
    let node
    while ((node = walker.nextNode())) {
      if (node.parentElement.closest(".path-dl")) continue
      for (let i = 0; i < node.data.length; i++) {
        if (/\s/.test(node.data[i])) space(node, i)
        else chars.push({ch: node.data[i], node, offset: i})
      }
    }
    const last = chars[chars.length - 1]
    if (last) space(last.node, last.offset)
  }

  // Joined by UTF-16 unit, so a position in `text` is a position in `chars`.
  return {chars, text: chars.map((c) => c.ch).join("")}
}

function occurrenceBefore(text, quote, index) {
  let count = 0
  let at = text.indexOf(quote)
  while (at !== -1 && at < index) {
    count++
    at = text.indexOf(quote, at + 1)
  }
  return count
}

// What is selected, when it is text of one reply; otherwise null.
function pickSelection() {
  const selection = document.getSelection()
  if (!selection || selection.rangeCount === 0 || selection.isCollapsed) return null

  const range = selection.getRangeAt(0)
  const start = range.startContainer
  const reply = (start.nodeType === 1 ? start : start.parentElement)?.closest(REPLY)
  if (!reply) return null

  // A triple click ends at the start of the next block, which can be outside.
  if (!reply.contains(range.endContainer)) {
    const past = range.cloneRange()
    past.setStartAfter(reply)
    if (past.toString().trim() !== "") return null
  }

  const {chars, text} = readReply(reply)
  const inside = new Map()
  const within = ({node, offset}) => {
    if (!inside.has(node)) {
      inside.set(node, range.intersectsNode(node) && {
        from: node === range.startContainer ? range.startOffset : 0,
        to: node === range.endContainer ? range.endOffset : node.data.length
      })
    }
    const part = inside.get(node)
    return part && offset >= part.from && offset < part.to
  }

  const first = chars.findIndex((c) => c.ch !== " " && within(c))
  if (first === -1) return null
  let last = chars.length - 1
  while (chars[last].ch === " " || !within(chars[last])) last--

  const quote = text.slice(first, last + 1)
  return {
    range,
    msg_id: reply.dataset.replyId,
    quote,
    occurrence: occurrenceBefore(text, quote, first)
  }
}

// The words of a point in one reply, as a Range. The repeat it asks for may be
// gone after an edit of the chat; then the last one there is the nearest.
function findQuote(reply, quote, occurrence) {
  const {chars, text} = readReply(reply)
  let found = -1
  let at = text.indexOf(quote)
  for (let n = 0; at !== -1 && n <= occurrence; n++) {
    found = at
    at = text.indexOf(quote, at + 1)
  }
  if (found === -1) return null

  const range = document.createRange()
  const end = chars[found + quote.length - 1]
  range.setStart(chars[found].node, chars[found].offset)
  range.setEnd(end.node, end.offset + 1)
  return range
}

export const SelectionBar = {
  mounted() {
    this.pick = null
    this.pressing = false
    this.note = this.el.querySelector(".selection-bar-note")
    this.off = new AbortController()
    const on = (target, event, fn, options = {}) =>
      target.addEventListener(event, fn, {...options, signal: this.off.signal})

    on(document, "selectionchange", () => this.selectionChanged())
    // While the mouse drags, the bar would jump along under the pointer.
    on(document, "pointerdown", (e) => {
      if (this.el.contains(e.target)) return
      this.pressing = e.pointerType === "mouse"
      if (this.pressing) this.hide()
    }, {capture: true})
    on(document, "pointerup", () => {
      this.pressing = false
      // The browser clears an old selection only after the pointer is up.
      setTimeout(() => this.selectionChanged(), 0)
    }, {capture: true})
    on(document, "pointercancel", () => { this.pressing = false }, {capture: true})
    on(document, "keydown", (e) => this.keyPressed(e), {capture: true})
    on(document, "scroll", () => this.place(), {capture: true, passive: true})
    on(window, "resize", () => this.place())

    // A press must not take the selection away before the click arrives.
    on(this.el, "mousedown", (e) => e.preventDefault())
    on(this.el, "click", (e) => {
      const button = e.target.closest("button[data-event]")
      if (button) this.send(button.dataset.event)
    })

    this.handleEvent("point-show", (point) => this.showPoint(point))
  },

  destroyed() {
    this.off.abort()
    clearTimeout(this.noteTimer)
    clearTimeout(this.shownTimer)
    this.clearShown()
  },

  selectionChanged() {
    if (this.pressing || this.el.contains(document.activeElement)) return
    const pick = pickSelection()
    if (!pick) return this.hide()
    // Escape closed the bar for these same words.
    if (this.dismissed === `${pick.msg_id}:${pick.occurrence}:${pick.quote}`) return
    clearTimeout(this.noteTimer)
    this.pick = pick
    this.dismissed = null
    this.note.textContent = ""
    this.el.hidden = false
    this.place()
  },

  hide() {
    clearTimeout(this.noteTimer)
    if (this.el.contains(document.activeElement)) document.activeElement.blur()
    this.pick = null
    this.dismissed = null
    this.el.hidden = true
  },

  keyPressed(e) {
    if (this.el.hidden || !this.pick) return

    if (e.key === "Escape") {
      const {msg_id, occurrence, quote} = this.pick
      e.preventDefault()
      e.stopPropagation()
      this.hide()
      this.dismissed = `${msg_id}:${occurrence}:${quote}`
    } else if (e.key === "Tab" && !e.shiftKey && !this.el.contains(document.activeElement)) {
      e.preventDefault()
      this.el.querySelector("button").focus()
    }
  },

  // Beside the selection and inside the window. Below it for a finger, because
  // the phone puts its own menu above.
  place() {
    if (this.el.hidden || !this.pick) return
    const pane = document.getElementById("messages")?.getBoundingClientRect()
    const words = this.pick.range.getBoundingClientRect()
    const bar = this.el.getBoundingClientRect()
    const gap = 8
    const top = pane ? pane.top : 0
    const bottom = pane ? pane.bottom : window.innerHeight

    // Scrolled out of the pane: the words are not there to point at.
    const gone = words.bottom < top || words.top > bottom
    this.el.style.visibility = gone ? "hidden" : "visible"

    const above = words.top - bar.height - gap
    const below = words.bottom + gap
    const finger = window.matchMedia("(pointer: coarse)").matches
    const y = above >= top && !finger ? above : below
    const x = words.left + words.width / 2 - bar.width / 2
    this.el.style.top = `${Math.max(top + gap, Math.min(y, bottom - bar.height - gap))}px`
    this.el.style.left = `${Math.max(gap, Math.min(x, window.innerWidth - bar.width - gap))}px`
  },

  send(event) {
    if (!this.pick) return
    const {msg_id, quote, occurrence} = this.pick
    this.pushEvent(event, {msg_id, quote, occurrence}, (reply) => {
      if (reply.error) {
        this.note.textContent = reply.error
        this.place()
      } else if (event === "point_save") {
        this.note.textContent = "Saved"
        this.place()
        this.noteTimer = setTimeout(() => this.finish(), NOTE_MS)
      } else {
        this.finish()
      }
    })
  },

  finish() {
    this.hide()
    document.getSelection()?.removeAllRanges()
  },

  // ── Back to a point's words ───────────────────────────────────────────

  showPoint({id, replies, quote, occurrence}) {
    const words = quote.split(/\s+/).join(" ")
    const all = Array.from(document.querySelectorAll(REPLY))
    const own = all.filter((reply) => replies.includes(reply.dataset.replyId))

    for (const reply of [...own, ...all]) {
      const range = findQuote(reply, words, occurrence)
      if (range) return this.reveal(range)
    }

    // Not there word for word. The reply itself is the next best place.
    if (own[0]) this.scrollTo(own[0].getBoundingClientRect())
    this.pushEvent("point_lost", {id})
  },

  reveal(range) {
    this.scrollTo(range.getBoundingClientRect())
    this.clearShown()
    if (window.Highlight && CSS.highlights) {
      CSS.highlights.set("point", new Highlight(range))
    } else {
      this.shown = range.startContainer.parentElement
      this.shown.classList.add("point-shown")
    }
    clearTimeout(this.shownTimer)
    this.shownTimer = setTimeout(() => this.clearShown(), SHOWN_MS)
  },

  clearShown() {
    if (window.Highlight && CSS.highlights) CSS.highlights.delete("point")
    if (this.shown) this.shown.classList.remove("point-shown")
    this.shown = null
  },

  // Instant: a smooth scroll starts near the bottom, where the pane still
  // follows a running reply and would pull the reader back down.
  scrollTo(rect) {
    const pane = document.getElementById("messages")
    if (!pane) return
    const box = pane.getBoundingClientRect()
    pane.scrollTo({
      top: pane.scrollTop + rect.top - box.top - box.height / 4,
      behavior: "instant"
    })
  }
}
