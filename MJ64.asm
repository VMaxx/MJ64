;=====================================================================
;  MJ64.asm
;  64-bit Windows (NASM syntax)
;  -------------------------------------------------------------
;  * Tray-icon program that "moves" the mouse once per second.
;  * The mouse move is performed with SendInput (dx=0, dy=0) instead of
;    GetCursorPos/SetCursorPos.
;  * Right-click on the tray icon quits the app.
;  * Tray icon is re-added if Explorer restarts (TaskbarCreated) and
;    retried every timer tick if it could not be added at startup.
;  * Coffee icon, because it keeps your screen awake.
;=====================================================================

        bits 64
        default rel                     ; RIP-relative addressing everywhere

;---------------------------------------------------------------------
;  Imports - Windows-x64 calling convention
;---------------------------------------------------------------------
        extern  GetLastError
        extern  RegisterClassExW
        extern  RegisterWindowMessageW
        extern  CreateWindowExW
        extern  DefWindowProcW
        extern  LoadIconW
        extern  LoadCursorW
        extern  Shell_NotifyIconW
        extern  GetModuleHandleW
        extern  SetTimer
        extern  KillTimer
        extern  GetMessageW
        extern  TranslateMessage
        extern  DispatchMessageW
        extern  PostQuitMessage
        extern  DestroyWindow
        extern  ExitProcess
        extern  SetThreadExecutionState
        extern  SendInput
        extern  CreateMutexW
        extern  MessageBoxW

;---------------------------------------------------------------------
;  Constants
;---------------------------------------------------------------------
%define NIM_ADD       0x00000000
%define NIM_MODIFY    0x00000001
%define NIM_DELETE    0x00000002

%define NIF_MESSAGE   0x00000001
%define NIF_ICON      0x00000002
%define NIF_TIP       0x00000004

%define WM_APP        0x8000
%define LM_MSG_TRAY   (WM_APP + 1)

%define WM_TIMER      0x0113
%define WM_DESTROY    0x0002
%define WM_RBUTTONUP  0x0205

%define WS_OVERLAPPEDWINDOW 0x00CF0000   ; hidden window - no WS_VISIBLE

%define NOTIFYICONDATA_SIZE 976          ; sizeof(NOTIFYICONDATAW) on x64 (Vista+)

%define IDC_ARROW          32512        ; MAKEINTRESOURCE(IDC_ARROW)
%define IDI_TRAY_ICON        102        ; our own icon resource (resource.h)

%define ES_CONTINUOUS        0x80000000
%define ES_DISPLAY_REQUIRED  0x00000002

%define ERROR_ALREADY_EXISTS 183
%define MB_OK                0
%define MB_ICONERROR         0x10

%define TIMER_ID             1

; SendInput-related constants
%define INPUT_MOUSE           0
%define MOUSEEVENTF_MOVE     0x0001
%define INPUT_SIZE           40      ; sizeof(INPUT) on x64

;---------------------------------------------------------------------
;  Data - Unicode strings (wide chars, zero-terminated)
;---------------------------------------------------------------------
section .data
    classNameW  dw 'T','r','a','y','I','c','o','n','C','l','a','s','s',0
    tipTextW    dw 'M','o','u','s','e',' ','m','o','v','e','r',0
    tipTextW_words equ ($ - tipTextW) / 2           ; chars incl. NUL
    mutexName   dw 'M','u','t','e','x','M','J','6','4',0   ; per-session (Local\) name
    taskbarMsgW dw 'T','a','s','k','b','a','r','C','r','e','a','t','e','d',0
    msgTitle    dw 'I','n','s','t','a','n','c','e',' ','R','u','n','n','i','n','g',0
    msgText     dw 'A','n','o','t','h','e','r',' ','i','n','s','t','a','n','c','e',' ','i','s',' ','r','u','n','n','i','n','g','!',0
    errTitle    dw 'M','J','6','4',0
    errText     dw 'S','t','a','r','t','u','p',' ','f','a','i','l','e','d',' ','(','w','i','n','d','o','w',' ','o','r',' ','t','i','m','e','r',')','.',0

;---------------------------------------------------------------------
;  BSS - runtime data
;---------------------------------------------------------------------
section .bss
    alignb 16
    ; WNDCLASSEXW (80 bytes) + NOTIFYICONDATAW (976 bytes) + MSG (48 bytes)
    wndclass        resb 80
    notifydata      resb NOTIFYICONDATA_SIZE
    hInst           resq 1
    hWnd            resq 1
    iconHandle      resq 1
    hMutex          resq 1
    msg             resb 96
    wmTaskbarCreated resd 1             ; registered "TaskbarCreated" msg id
    iconAdded       resd 1              ; 1 once NIM_ADD has succeeded

    ; INPUT structure used by SendInput (single entry, 40 bytes)
    alignb 8
    send_input      resb INPUT_SIZE

;---------------------------------------------------------------------
;  Window procedure
;  Frame: sub rsp,40 -> 16-byte aligned stack + 32-byte shadow space.
;  RCX/RDX/R8/R9 are left untouched until we know which branch we take,
;  so the default path can forward them to DefWindowProcW.
;---------------------------------------------------------------------
section .text
global  WinProc
WinProc:
    sub     rsp, 40                 ; prolog (described in .xdata)
.prolog_end:
    ; RCX = hWnd, RDX = uMsg, R8 = wParam, R9 = lParam
    cmp     edx, WM_TIMER
    je      .handle_timer
    cmp     edx, LM_MSG_TRAY
    je      .handle_tray
    cmp     edx, WM_DESTROY
    je      .handle_destroy
    mov     r10d, [wmTaskbarCreated]
    test    r10d, r10d
    jz      .default
    cmp     edx, r10d
    je      .handle_taskbar_created

.default:
    call    DefWindowProcW          ; same args, result in RAX
    add     rsp, 40
    ret

.handle_timer:
    ; Send a dummy mouse input (dx=0, dy=0) - resets the idle timer.
    mov     ecx, 1                  ; cInputs = 1
    lea     rdx, [send_input]       ; LPINPUT pInputs
    mov     r8d, INPUT_SIZE         ; cbSize = sizeof(INPUT)
    call    SendInput

    ; Tray icon not there yet (e.g. started before Explorer)? Retry.
    cmp     dword [iconAdded], 0
    jne     .ret0
    call    add_tray_icon
    jmp     .ret0

.handle_taskbar_created:
    ; Explorer (re)started - our icon is gone, add it again.
    mov     dword [iconAdded], 0
    call    add_tray_icon
    jmp     .ret0

.handle_tray:
    ; lParam (R9) = mouse message (e.g. WM_RBUTTONUP)
    cmp     r9d, WM_RBUTTONUP
    jne     .ret0

    ; Quit: stop the timer, remove the tray icon, post WM_QUIT
    mov     rcx, [hWnd]
    mov     edx, TIMER_ID
    call    KillTimer

    mov     ecx, NIM_DELETE
    lea     rdx, [notifydata]
    call    Shell_NotifyIconW
    mov     dword [iconAdded], 0

    xor     ecx, ecx                ; ExitCode = 0
    call    PostQuitMessage
    jmp     .ret0

.handle_destroy:
    xor     ecx, ecx
    call    PostQuitMessage

.ret0:
    xor     eax, eax                ; LRESULT = 0
    add     rsp, 40
    ret
WinProc_end:

;---------------------------------------------------------------------
;  add_tray_icon - Shell_NotifyIconW(NIM_ADD); sets iconAdded on success
;---------------------------------------------------------------------
add_tray_icon:
    sub     rsp, 40
.prolog_end:
    mov     ecx, NIM_ADD
    lea     rdx, [notifydata]
    call    Shell_NotifyIconW
    test    eax, eax
    jz      .done
    mov     dword [iconAdded], 1
.done:
    add     rsp, 40
    ret
add_tray_icon_end:

;---------------------------------------------------------------------
;  Entry point - start (no CRT)
;  Frame: sub rsp,0x68 -> 16-byte aligned, room for 12 stack args
;  (CreateWindowExW) including the 32-byte shadow space.
;---------------------------------------------------------------------
global  start
start:
    sub     rsp, 68h
.prolog_end:

    ; CreateMutexW(NULL, FALSE, L"MutexMJ64") - single-instance check
    xor     ecx, ecx                ; lpMutexAttributes (NULL)
    xor     edx, edx                ; bInitialOwner (FALSE)
    lea     r8, [mutexName]         ; lpName (per-session namespace)
    call    CreateMutexW
    mov     [hMutex], rax
    call    GetLastError
    cmp     eax, ERROR_ALREADY_EXISTS
    je      already_running

    ; -----------------------------------------------------------------
    ;  Keep the display (and therefore the system) awake while we run
    ; -----------------------------------------------------------------
    mov     ecx, ES_CONTINUOUS | ES_DISPLAY_REQUIRED
    call    SetThreadExecutionState

    ; -----------------------------------------------------------------
    ;  1) Get a real HINSTANCE for this module
    ; -----------------------------------------------------------------
    xor     ecx, ecx                ; GetModuleHandleW(NULL)
    call    GetModuleHandleW
    mov     [hInst], rax

    ; -----------------------------------------------------------------
    ;  2) Register the "TaskbarCreated" message (Explorer restart)
    ; -----------------------------------------------------------------
    lea     rcx, [taskbarMsgW]
    call    RegisterWindowMessageW
    mov     [wmTaskbarCreated], eax ; 0 on failure -> feature disabled

    ; -----------------------------------------------------------------
    ;  3) Zero-initialize a WNDCLASSEXW (80 bytes) and fill it
    ; -----------------------------------------------------------------
    lea     rdi, [wndclass]
    xor     eax, eax
    mov     ecx, 80/8
    rep     stosq

    mov     dword [wndclass+0], 80                ; cbSize
    lea     rax, [WinProc]
    mov     [wndclass+8], rax                     ; lpfnWndProc
    mov     rax, [hInst]
    mov     [wndclass+24], rax                    ; hInstance
    lea     rax, [classNameW]
    mov     [wndclass+64], rax                    ; lpszClassName

    ; -----------------------------------------------------------------
    ;  4) Load our tray icon (IDI_TRAY_ICON) and cursor (IDC_ARROW)
    ; -----------------------------------------------------------------
    mov     rcx, [hInst]
    mov     edx, IDI_TRAY_ICON
    call    LoadIconW
    mov     [iconHandle], rax
    mov     [wndclass+32], rax                    ; hIcon

    xor     ecx, ecx
    mov     edx, IDC_ARROW
    call    LoadCursorW
    mov     [wndclass+40], rax                    ; hCursor

    ; -----------------------------------------------------------------
    ;  5) Register the window class
    ; -----------------------------------------------------------------
    lea     rcx, [wndclass]
    call    RegisterClassExW
    test    eax, eax
    jz      startup_failed

    ; -----------------------------------------------------------------
    ;  6) Create a hidden top-level window (no WS_VISIBLE).
    ;     Top-level (not HWND_MESSAGE) so it receives the
    ;     TaskbarCreated broadcast.
    ; -----------------------------------------------------------------
    xor     ecx, ecx                 ; dwExStyle = 0
    lea     rdx, [classNameW]        ; lpClassName (wide)
    xor     r8d, r8d                 ; lpWindowName = NULL
    mov     r9d, WS_OVERLAPPEDWINDOW ; dwStyle (no WS_VISIBLE)
    xor     eax, eax
    mov     [rsp+20h], rax           ; X
    mov     [rsp+28h], rax           ; Y
    mov     [rsp+30h], rax           ; nWidth
    mov     [rsp+38h], rax           ; nHeight
    mov     [rsp+40h], rax           ; hWndParent = NULL
    mov     [rsp+48h], rax           ; hMenu = NULL
    mov     [rsp+58h], rax           ; lpParam = NULL
    mov     rax, [hInst]
    mov     [rsp+50h], rax           ; hInstance
    call    CreateWindowExW
    test    rax, rax
    jz      startup_failed
    mov     [hWnd], rax

    ; -----------------------------------------------------------------
    ;  7) Build NOTIFYICONDATAW (zeroed, then fill the fields we need)
    ; -----------------------------------------------------------------
    lea     rdi, [notifydata]
    xor     eax, eax
    mov     ecx, NOTIFYICONDATA_SIZE/8
    rep     stosq

    mov     dword [notifydata+0], NOTIFYICONDATA_SIZE   ; cbSize
    mov     rax, [hWnd]
    mov     [notifydata+8], rax                       ; hWnd
    mov     dword [notifydata+16], 1                  ; uID (any non-zero)
    mov     dword [notifydata+20], NIF_MESSAGE | NIF_ICON | NIF_TIP
    mov     dword [notifydata+24], LM_MSG_TRAY        ; uCallbackMessage
    mov     rax, [iconHandle]
    mov     [notifydata+32], rax                      ; hIcon

    ; Copy tip text -> szTip (WCHAR[128]) at offset 40
    lea     rsi, [tipTextW]
    lea     rdi, [notifydata+40]
    mov     ecx, tipTextW_words
    rep     movsw

    ; -----------------------------------------------------------------
    ;  8) Add the tray icon. If the taskbar isn't up yet this fails;
    ;     the timer handler keeps retrying until it succeeds.
    ; -----------------------------------------------------------------
    call    add_tray_icon

    ; -----------------------------------------------------------------
    ;  9) Initialise the SendInput buffer (one INPUT record)
    ; -----------------------------------------------------------------
    lea     rdi, [send_input]
    xor     eax, eax
    mov     ecx, INPUT_SIZE/8
    rep     stosq

    mov     dword [send_input], INPUT_MOUSE          ; type = INPUT_MOUSE
    ; MOUSEINPUT union starts at offset 8:
    ;   8  LONG      dx
    ;  12  LONG      dy
    ;  16  DWORD     mouseData
    ;  20  DWORD     dwFlags     <- set this
    ;  24  DWORD     time
    ;  28  (padding)
    ;  32  ULONG_PTR dwExtraInfo
    mov     dword [send_input+20], MOUSEEVENTF_MOVE ; dx=dy=0

    ; -----------------------------------------------------------------
    ; 10) Create a 1-second timer that drives the dummy input
    ; -----------------------------------------------------------------
    mov     rcx, [hWnd]
    mov     edx, TIMER_ID
    mov     r8d, 1000                  ; 1000 ms
    xor     r9d, r9d                   ; lpTimerFunc = NULL -> WM_TIMER
    call    SetTimer
    test    rax, rax
    jz      startup_failed_window

    ; -----------------------------------------------------------------
    ; 11) Main message loop
    ;     GetMessageW: >0 message, 0 WM_QUIT, -1 error
    ; -----------------------------------------------------------------
msg_loop:
    lea     rcx, [msg]
    xor     edx, edx                  ; hWnd = NULL (all messages)
    xor     r8d, r8d
    xor     r9d, r9d
    call    GetMessageW
    test    eax, eax
    jz      msg_loop_exit             ; WM_QUIT
    cmp     eax, -1
    je      msg_loop_exit             ; error - don't spin forever

    lea     rcx, [msg]
    call    TranslateMessage
    lea     rcx, [msg]
    call    DispatchMessageW
    jmp     msg_loop

msg_loop_exit:
    ; -----------------------------------------------------------------
    ; 12) Clean-up - remove tray icon (no-op if already removed)
    ; -----------------------------------------------------------------
    mov     ecx, NIM_DELETE
    lea     rdx, [notifydata]
    call    Shell_NotifyIconW

    mov     rcx, [hWnd]
    call    DestroyWindow

    xor     ecx, ecx                  ; exit code 0
    call    ExitProcess

startup_failed_window:
    mov     ecx, NIM_DELETE
    lea     rdx, [notifydata]
    call    Shell_NotifyIconW
startup_failed:
    xor     ecx, ecx
    lea     rdx, [errText]
    lea     r8, [errTitle]
    mov     r9d, MB_OK | MB_ICONERROR
    call    MessageBoxW
    mov     ecx, 1
    call    ExitProcess

already_running:
    xor     ecx, ecx
    lea     rdx, [msgText]
    lea     r8, [msgTitle]
    mov     r9d, MB_OK
    call    MessageBoxW
    xor     ecx, ecx
    call    ExitProcess
start_end:

;---------------------------------------------------------------------
;  Unwind information (.pdata / .xdata) so stack walks and exception
;  dispatch through our frames work.  Each function has a single
;  4-byte prolog "sub rsp, imm8" -> one UWOP_ALLOC_SMALL code:
;    byte = ((size-8)/8 << 4) | 2
;---------------------------------------------------------------------
section .xdata rdata align=8
unwind_alloc40:                         ; sub rsp, 40
    db 1, (WinProc.prolog_end - WinProc), 1, 0
    db (WinProc.prolog_end - WinProc), ((40-8)/8 << 4) | 2
    dw 0                                ; pad to even number of codes
unwind_alloc68h:                        ; sub rsp, 68h
    db 1, (start.prolog_end - start), 1, 0
    db (start.prolog_end - start), ((68h-8)/8 << 4) | 2
    dw 0

section .pdata rdata align=4
    dd WinProc       wrt ..imagebase, WinProc_end       wrt ..imagebase, unwind_alloc40  wrt ..imagebase
    dd add_tray_icon wrt ..imagebase, add_tray_icon_end wrt ..imagebase, unwind_alloc40  wrt ..imagebase
    dd start         wrt ..imagebase, start_end         wrt ..imagebase, unwind_alloc68h wrt ..imagebase
