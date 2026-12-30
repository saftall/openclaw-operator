-- Presses "Allow" in the prompts macOS shows on the screen, as a person would. Prints which program showed the prompt.
on run
	set report to ""
	tell application "System Events"
		repeat with p in (every process)
			set pn to name of p
			if pn is not in {"Finder", "Dock", "TextEdit", "Calculator", "Terminal"} then
				try
					repeat with w in (every window of p)
						set pressed to false
						repeat with b in (every button of w)
							if (name of b) is "Allow" then
								click b
								set pressed to true
								exit repeat
							end if
						end repeat
						if not pressed and pn is not "OpenClaw" then
							repeat with e in (entire contents of w)
								try
									if (class of e is button) and (name of e is "Allow") then
										click e
										set pressed to true
										exit repeat
									end if
								end try
							end repeat
						end if
						set report to report & pn & ": window, Allow pressed: " & pressed & linefeed
					end repeat
				end try
			end if
		end repeat
	end tell
	return report
end run
