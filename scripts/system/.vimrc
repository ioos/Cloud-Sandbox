" Disable automatic indentation
set noautoindent     " don’t copy indent from current line
set nosmartindent    " don’t do C-like smart indents
set nocindent        " disable indenting code in C style
set indentexpr=

" Turn off filetype-based indenting (if you have it on)
filetype indent off

" Disable automatic comment continuation
set formatoptions-=c
set formatoptions-=r
set formatoptions-=o

" Prevent filetype plugins from overriding these settings
" Newer recommendations
" augroup DisableAutoFormatting
"    autocmd!
"    autocmd FileType * setlocal noautoindent nosmartindent nocindent indentexpr=
"    autocmd FileType * setlocal formatoptions-=cro
"augroup END
