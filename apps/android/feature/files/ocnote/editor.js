import { Editor, Extension, getSchema } from '@tiptap/core'
import { Plugin } from '@tiptap/pm/state'
import StarterKit from '@tiptap/starter-kit'
import Link from '@tiptap/extension-link'
import Image from '@tiptap/extension-image'
import { Table, TableCell, TableHeader, TableRow } from '@tiptap/extension-table'
import TaskItem from '@tiptap/extension-task-item'
import TaskList from '@tiptap/extension-task-list'
import TextAlign from '@tiptap/extension-text-align'
import { BackgroundColor, Color, FontFamily, FontSize, LineHeight, TextStyle } from '@tiptap/extension-text-style'
import Subscript from '@tiptap/extension-subscript'
import Superscript from '@tiptap/extension-superscript'

const maxDocumentLength = 2 * 1024 * 1024
const hasOwn = (object, key) => Object.prototype.hasOwnProperty.call(object, key)

// Keep the web editor's metadata in JSON. Render neither an anchor nor an image with a source.
const InertLink = Link.extend({
  renderHTML() { return ['span', { class: 'note-link' }, 0] },
  parseHTML() { return [] },
}).configure({
  openOnClick: false,
  autolink: false,
  linkOnPaste: false,
  HTMLAttributes: { target: '_blank', rel: 'noopener noreferrer' },
})

const OfflineImage = Image.extend({
  renderHTML({ node }) {
    const imageLabel = document.body.dataset.imageLabel
    return ['figure', { class: 'note-image', role: 'img', 'aria-label': imageLabel },
      node.attrs.alt || node.attrs.title || imageLabel]
  },
  parseHTML() { return [] },
  addInputRules() { return [] },
})

const HeadingMetadata = Extension.create({
  name: 'headingMetadata',
  addGlobalAttributes() {
    return [{
      types: ['heading'],
      attributes: {
        id: { default: null, rendered: false },
        'data-toc-id': { default: null, rendered: false },
      },
    }]
  },
})

const PlainTextPaste = Extension.create({
  name: 'plainTextPaste',
  addProseMirrorPlugins() {
    return [new Plugin({
      props: {
        handleDOMEvents: {
          // Block HTML and attachments before they reach a DOM parser.
          paste(view, event) {
            event.preventDefault()
            const text = event.clipboardData?.getData('text/plain')
            if (view.editable && text && text.length <= maxDocumentLength) view.pasteText(text)
            return true
          },
          drop(_view, event) {
            event.preventDefault()
            return true
          },
        },
      },
    })]
  },
})

const extensions = [
  StarterKit.configure({ link: false, trailingNode: false }),
  InertLink,
  OfflineImage.configure({ inline: false }),
  Table.configure({ resizable: false }),
  TableRow,
  TableCell,
  TableHeader,
  TaskList,
  TaskItem.configure({ nested: true }),
  TextAlign.configure({ types: ['heading', 'paragraph'] }),
  FontFamily, TextStyle, Color, BackgroundColor, FontSize, LineHeight,
  Subscript, Superscript, HeadingMetadata, PlainTextPaste,
]
const schema = getSchema(extensions)

function requireValid(condition) {
  if (!condition) throw new Error('Unsupported note')
}

function scalar(value) {
  return value === null || ['string', 'number', 'boolean'].includes(typeof value)
}

function validAttrs(type, attrs) {
  if (!attrs) return
  for (const [key, value] of Object.entries(attrs)) {
    if (value === null) continue
    if (key === 'colwidth') {
      requireValid(Array.isArray(value) && value.length <= 100 && value.every(n => Number.isInteger(n) && n > 0 && n <= 10000))
    } else if (['colspan', 'rowspan', 'start', 'level'].includes(key)) {
      requireValid(Number.isSafeInteger(value) && value > 0 && value <= 10000)
    } else if (key === 'checked') {
      requireValid(typeof value === 'boolean')
    } else if (type === 'image' && ['width', 'height'].includes(key)) {
      requireValid((Number.isSafeInteger(value) && value > 0) || /^\d{1,5}(?:px|%)?$/.test(value))
    } else {
      requireValid(typeof value === 'string')
      if (key === 'textAlign') requireValid(['left', 'center', 'right', 'justify'].includes(value))
      // These attributes are rendered in a style declaration by Tiptap.
      if (type === 'textStyle') requireValid(!/[;{}\\<>]/.test(value) && !/(?:url|image-set|var)\s*\(/i.test(value))
    }
  }
}

function equivalentJson(source, normalized, depth = 0) {
  requireValid(depth <= 80)
  if (scalar(source)) return source === normalized
  if (Array.isArray(source)) {
    return Array.isArray(normalized) && source.length === normalized.length &&
      source.every((value, index) => equivalentJson(value, normalized[index], depth + 1))
  }
  return normalized && typeof normalized === 'object' && !Array.isArray(normalized) &&
    Object.keys(source).length === Object.keys(normalized).length &&
    Object.keys(source).every(key => hasOwn(normalized, key) && equivalentJson(source[key], normalized[key], depth + 1))
}

function checkShape(node, depth = 0, mark = false) {
  requireValid(depth <= 32 && node && typeof node === 'object' && !Array.isArray(node))
  const types = mark ? schema.marks : schema.nodes
  requireValid(typeof node.type === 'string' && hasOwn(types, node.type))
  const type = types[node.type]
  const allowedKeys = mark ? ['type', 'attrs'] : ['type', 'attrs', 'content', 'marks', 'text']
  requireValid(Object.keys(node).every(key => allowedKeys.includes(key)))
  if ('attrs' in node) {
    requireValid(node.attrs && typeof node.attrs === 'object' && !Array.isArray(node.attrs))
    requireValid(Object.keys(node.attrs).every(key => hasOwn(type.attrs, key)))
    validAttrs(node.type, node.attrs)
  }
  if ('text' in node) requireValid(node.type === 'text' && typeof node.text === 'string')
  if ('content' in node) {
    requireValid(Array.isArray(node.content))
    node.content.forEach(child => checkShape(child, depth + 1))
  }
  if ('marks' in node) {
    requireValid(Array.isArray(node.marks))
    node.marks.forEach(child => checkShape(child, depth + 1, true))
  }
}

// Accept an omitted schema default, but never discard a provided field or rewrite a provided value.
function preservesFields(source, normalized) {
  return source.type === normalized.type && source.text === normalized.text &&
    Object.entries(source.attrs || {}).every(([key, value]) => equivalentJson(value, normalized.attrs?.[key])) &&
    sameChildren(source.content, normalized.content) && sameChildren(source.marks, normalized.marks)
}

function sameChildren(source = [], normalized = []) {
  return source.length === normalized.length &&
    source.every((node, index) => preservesFields(node, normalized[index]))
}

// JSON.parse otherwise silently keeps only the last repeated key.
function parseUniqueKeys(source) {
  const parsed = JSON.parse(source)
  const tokenPattern = /"(?:[^"\\]|\\.)*"|[{}[\]:,]|[^\s{}[\]:,"]+/g
  const stack = []
  let keyCandidate
  for (const [token] of source.matchAll(tokenPattern)) {
    if (token === '{') stack.push(new Set())
    if (token === '[') stack.push(null)
    if (token === '}' || token === ']') stack.pop()
    if (token === ':') {
      const key = JSON.parse(keyCandidate)
      const entries = stack[stack.length - 1]
      requireValid(!entries.has(key))
      entries.add(key)
    }
    keyCandidate = token
  }
  return parsed
}

function parseNote(source) {
  requireValid(typeof source === 'string' && source.length <= maxDocumentLength)
  const raw = source === '' ? { type: 'doc', content: [{ type: 'paragraph' }] } : parseUniqueKeys(source)
  checkShape(raw)
  const doc = schema.nodeFromJSON(raw)
  requireValid(doc.type === schema.topNodeType)
  doc.check()
  requireValid(preservesFields(raw, doc.toJSON()))
  return doc
}

function serializeNote(editor) {
  const normalized = editor.getJSON()
  const source = JSON.stringify(normalized)
  requireValid(source.length <= maxDocumentLength)
  checkShape(normalized)
  editor.state.doc.check()
  return source
}

const commands = {
  bold: chain => chain.toggleBold(),
  italic: chain => chain.toggleItalic(),
  underline: chain => chain.toggleUnderline(),
  strike: chain => chain.toggleStrike(),
  heading: chain => chain.toggleHeading({ level: 2 }),
  bullets: chain => chain.toggleBulletList(),
  numbered: chain => chain.toggleOrderedList(),
  tasks: chain => chain.toggleTaskList(),
  quote: chain => chain.toggleBlockquote(),
  undo: chain => chain.undo(),
  redo: chain => chain.redo(),
}

function connect(event) {
  if (event.data !== 'raiun-ocnote' || event.ports.length !== 1) return
  window.removeEventListener('message', connect)
  const port = event.ports[0]
  let editor
  let originalDocument
  let originalState
  const send = (type, data = {}) => port.postMessage(JSON.stringify({ type, ...data }))
  port.onmessage = ({ data }) => {
    const request = JSON.parse(data)
    try {
      switch (request.type) {
        case 'load': {
          if (editor) return
          const doc = parseNote(request.document)
          document.body.dataset.imageLabel = request.imageLabel
          document.body.style.color = request.foreground
          document.body.style.backgroundColor = request.background
          document.documentElement.style.colorScheme = request.dark ? 'dark' : 'light'
          editor = new Editor({
            element: document.getElementById('editor'),
            extensions,
            content: doc.toJSON(),
            editable: !request.readOnly,
            injectCSS: false,
            editorProps: { attributes: { role: 'textbox', 'aria-multiline': 'true', 'aria-label': request.label } },
            onUpdate({ editor: current }) {
              try {
                if (current.isEditable) {
                  const document = originalState.eq(current.state.doc)
                    ? originalDocument
                    : serializeNote(current)
                  send('change', { document })
                }
              } catch {
                current.setEditable(false)
                send('unsupported')
              }
            },
          })
          requireValid(equivalentJson(doc.toJSON(), editor.getJSON()))
          originalState = editor.state.doc
          originalDocument = request.document
          send('ready')
          break
        }
        case 'command':
          if (editor?.isEditable && hasOwn(commands, request.command)) {
            commands[request.command](editor.chain().focus()).run()
          }
          break
        case 'snapshot': {
          editor?.view.dom.blur()
          requestAnimationFrame(() => {
            try {
              const document = editor?.isEditable
                ? originalState.eq(editor.state.doc) ? originalDocument : serializeNote(editor)
                : null
              send('snapshot', { id: request.id, document })
            } catch {
              editor?.setEditable(false)
              send('unsupported')
            }
          })
          break
        }
        case 'editability':
          editor?.setEditable(!request.readOnly)
          break
      }
    } catch {
      editor?.destroy()
      editor = null
      send('unsupported')
    }
  }
}
window.addEventListener('message', connect)
