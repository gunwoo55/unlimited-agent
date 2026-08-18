$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

try {
  $json = [Console]::In.ReadToEnd()
  if ([string]::IsNullOrWhiteSpace($json)) { throw 'Approval request was empty.' }
  $request = $json | ConvertFrom-Json

  $form = New-Object System.Windows.Forms.Form
  $form.Text = 'Unlimited Agent - Approval required'
  $form.StartPosition = 'CenterScreen'
  $form.Size = New-Object System.Drawing.Size(840, 680)
  $form.MinimumSize = New-Object System.Drawing.Size(700, 520)
  $form.TopMost = $true
  $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

  $title = New-Object System.Windows.Forms.Label
  $title.Text = 'ChatGPT wants to run one action on this PC'
  $title.Font = New-Object System.Drawing.Font('Segoe UI', 14, [System.Drawing.FontStyle]::Bold)
  $title.Location = New-Object System.Drawing.Point(18, 16)
  $title.AutoSize = $true
  $form.Controls.Add($title)

  $toolLabel = New-Object System.Windows.Forms.Label
  $toolLabel.Text = "Tool: $($request.tool)"
  $toolLabel.Location = New-Object System.Drawing.Point(20, 54)
  $toolLabel.AutoSize = $true
  $form.Controls.Add($toolLabel)

  $instruction = New-Object System.Windows.Forms.Label
  $instruction.Text = 'Review the complete action below. Deny it if anything is unexpected.'
  $instruction.Location = New-Object System.Drawing.Point(20, 78)
  $instruction.AutoSize = $true
  $form.Controls.Add($instruction)

  $details = New-Object System.Windows.Forms.TextBox
  $details.Location = New-Object System.Drawing.Point(20, 104)
  $details.Size = New-Object System.Drawing.Size(785, 455)
  $details.Anchor = 'Top,Bottom,Left,Right'
  $details.Multiline = $true
  $details.ReadOnly = $true
  $details.WordWrap = $false
  $details.ScrollBars = 'Both'
  $details.Font = New-Object System.Drawing.Font('Consolas', 9)
  $details.Text = [string]$request.summary
  $form.Controls.Add($details)

  $fingerprint = New-Object System.Windows.Forms.Label
  $fingerprint.Text = "Request fingerprint: $($request.fingerprint)"
  $fingerprint.Location = New-Object System.Drawing.Point(20, 570)
  $fingerprint.Size = New-Object System.Drawing.Size(785, 22)
  $fingerprint.Anchor = 'Bottom,Left,Right'
  $form.Controls.Add($fingerprint)

  $deny = New-Object System.Windows.Forms.Button
  $deny.Text = 'Deny'
  $deny.Location = New-Object System.Drawing.Point(610, 600)
  $deny.Size = New-Object System.Drawing.Size(90, 32)
  $deny.Anchor = 'Bottom,Right'
  $deny.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
  $form.Controls.Add($deny)
  $form.AcceptButton = $deny
  $form.CancelButton = $deny

  $allow = New-Object System.Windows.Forms.Button
  $allow.Text = 'Allow once'
  $allow.Location = New-Object System.Drawing.Point(710, 600)
  $allow.Size = New-Object System.Drawing.Size(95, 32)
  $allow.Anchor = 'Bottom,Right'
  $allow.DialogResult = [System.Windows.Forms.DialogResult]::OK
  $form.Controls.Add($allow)

  $form.ActiveControl = $details
  $choice = $form.ShowDialog()
  if ($choice -eq [System.Windows.Forms.DialogResult]::OK) {
    [Console]::Out.WriteLine('APPROVED')
    exit 0
  }
} catch {
  # Fail closed if the approval UI cannot be displayed or decoded.
}

[Console]::Out.WriteLine('DENIED')
exit 1
