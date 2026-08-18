# Tool contract

Unlimited Agent is a **tool-only** private ChatGPT app. It has no ChatGPT widget; the local Windows settings window owns pairing and permissions. The Secure MCP Tunnel launches the stdio MCP server and exposes it to the paired private app.

| Tool | Intent | Read-only | Local approval in default policy |
| --- | --- | ---: | ---: |
| `system_info` | Inspect Windows and active policy | Yes | No |
| `path_info` | Inspect one path | Yes | No |
| `list_directory` | List a folder | Yes | No |
| `search_files` | Search names or contents | Yes | No |
| `read_file` | Read text or binary data | Yes | No |
| `write_file` | Create, append, or overwrite a file | No | Yes |
| `edit_file` | Replace exact text in a file | No | Yes |
| `file_operation` | Copy, move, delete, or create paths | No | Yes |
| `exec` | Run PowerShell | No | Yes |
| `start_job` | Start background PowerShell | No | Yes |
| `job_status` | Poll background work | Yes | No |
| `stop_job` | Stop a background process tree | No | Yes |
| `launch_program` | Launch a local application | No | Yes |
| `http_request` | Make HTTP requests or download a file | No | Yes |
| `screenshot` | Capture the desktop | Yes | Yes (sensitive read) |
| `list_windows` | Enumerate desktop windows | Yes | Yes (sensitive read) |
| `window_control` | Focus/minimize/maximize/close a window | No | Yes |
| `computer_input` | Send mouse and keyboard actions | No | Yes |
| `clipboard` | Read or replace clipboard text | Mixed | Yes (sensitive read/write) |
| `open_url` | Open a URL in a Chrome profile | No | Yes |
| `browser_control` | Open/navigate Chrome tabs | No | Yes |

All definitions include MCP annotations. Tool calls are gated in one central policy wrapper so newly registered tools cannot accidentally bypass authorization.
