Attribute VB_Name = "modLaporanHarian"
Option Explicit

' DWH Data Retention - Laporan Harian Initial Cut-off v0.1
' SetupLaporanQueries : creates / updates the Power Query queries listed on sheet Setup
'                       (cfgQueryList: name | M template | target sheet or empty) and loads them at A4.
' BuatLaporanPDF      : refreshes all data and saves sheet Laporan as Laporan_Cutoff_<yyyy-mm-dd>.pdf.

Private Const MASHUP_SRC As String = "OLEDB;Provider=Microsoft.Mashup.OleDb.1;Data Source=$Workbook$;Location="

Public Sub SetupLaporanQueries()
    Dim server As String, db As String
    Dim list As Range, i As Long, qName As String, m As String, target As String, done As String

    server = Trim$(CStr(ThisWorkbook.Names("cfgSqlServer").RefersToRange.Value))
    db = Trim$(CStr(ThisWorkbook.Names("cfgDatabase").RefersToRange.Value))

    If server = "" Or db = "" Then
        MsgBox "Isi SQL Server dan Database di sheet Setup dulu.", vbExclamation
        Exit Sub
    End If
    If InStr(server, """") > 0 Or InStr(db, """") > 0 Then
        MsgBox "SQL Server and Database must not contain double quotes.", vbExclamation
        Exit Sub
    End If
    Set list = ThisWorkbook.Names("cfgQueryList").RefersToRange
    Application.ScreenUpdating = False
    On Error GoTo Fail
    ' The RunId is read from an Excel cell and combined with the SQL source:
    ' ignore privacy levels for this workbook, otherwise Formula.Firewall stops the refresh.
    ThisWorkbook.Queries.FastCombine = True
    ' 1st pass: create or update every query (connection-only ones are referenced by the others)
    For i = 1 To list.Rows.Count
        qName = Trim$(CStr(list.Cells(i, 1).Value))
        If qName <> "" Then
            m = CStr(list.Cells(i, 2).Value)
            m = Replace(m, "#SERVER#", server)
            m = Replace(m, "#DATABASE#", db)
            UpsertQuery qName, m
        End If
    Next i
    ' 2nd pass: load and refresh the queries that have a target sheet
    For i = 1 To list.Rows.Count
        qName = Trim$(CStr(list.Cells(i, 1).Value))
        target = Trim$(CStr(list.Cells(i, 3).Value))
        If qName <> "" And target <> "" Then
            LoadQueryToSheet qName, target
            done = done & vbLf & "  " & qName
        End If
    Next i
    Application.CalculateFull
    Application.ScreenUpdating = True
    MsgBox "Queries created and refreshed:" & done & vbLf & vbLf & _
           "Selanjutnya: isi sheet Isian lalu jalankan BuatLaporanPDF.", vbInformation
    Exit Sub

Fail:
    Application.ScreenUpdating = True
    MsgBox "Stopped at query " & qName & ":" & vbLf & Err.Description & vbLf & vbLf & _
           "If this is a credentials or privacy error: Data > Get Data > Data Source Settings, " & _
           "set the credentials for " & server & ", then run the macro again.", vbCritical
End Sub

Private Sub UpsertQuery(ByVal qName As String, ByVal m As String)
    Dim q As Object
    On Error Resume Next
    Set q = ThisWorkbook.Queries(qName)
    On Error GoTo 0
    If q Is Nothing Then
        ThisWorkbook.Queries.Add Name:=qName, Formula:=m
    Else
        q.Formula = m
    End If
End Sub

Private Function FindQueryTable(ByVal ws As Worksheet, ByVal qName As String) As ListObject
    Dim lo As ListObject, qt As Object, cn As String
    For Each lo In ws.ListObjects
        Set qt = Nothing
        cn = ""
        On Error Resume Next
        Set qt = lo.QueryTable
        If Not qt Is Nothing Then cn = CStr(qt.Connection)
        On Error GoTo 0
        If InStr(1, cn, "Location=" & qName & ";", vbTextCompare) > 0 Then
            Set FindQueryTable = lo
            Exit Function
        End If
    Next lo
End Function

Private Sub LoadQueryToSheet(ByVal qName As String, ByVal target As String)
    Dim ws As Worksheet, lo As ListObject, k As Long
    Set ws = ThisWorkbook.Worksheets(target)
    Set lo = FindQueryTable(ws, qName)
    If lo Is Nothing Then
        ' Remove any other table on this result sheet
        For k = ws.ListObjects.Count To 1 Step -1
            ws.ListObjects(k).Delete
        Next k
        ws.Range("A4:BZ5").ClearContents
        Set lo = ws.ListObjects.Add(SourceType:=0, _
                 Source:=MASHUP_SRC & qName & ";Extended Properties=""""", _
                 Destination:=ws.Range("$A$4"))
        With lo.QueryTable
            .CommandType = xlCmdSql
            .CommandText = Array("SELECT * FROM [" & qName & "]")
            .RowNumbers = False
            .FillAdjacentFormulas = False
            .PreserveFormatting = True
            .RefreshOnFileOpen = False
            .BackgroundQuery = False
            .RefreshStyle = xlInsertDeleteCells
            .SavePassword = False
            .SaveData = True
            .AdjustColumnWidth = False
            .RefreshPeriod = 0
            .PreserveColumnInfo = True
        End With
        On Error Resume Next
        lo.DisplayName = qName
        On Error GoTo 0
    End If
    lo.QueryTable.Refresh BackgroundQuery:=False
End Sub

Public Sub BuatLaporanPDF()
    Dim repDate As Date, folder As String, fileName As String, v As Variant, msg As String

    On Error GoTo Fail
    Application.StatusBar = "Refresh data laporan..."
    ThisWorkbook.RefreshAll
    Application.CalculateUntilAsyncQueriesDone
    Application.CalculateFull
    Application.StatusBar = False

    v = ThisWorkbook.Worksheets("Laporan").Range("D4").Value
    If IsDate(v) Then repDate = CDate(v) Else repDate = Date

    msg = CStr(ThisWorkbook.Worksheets("Laporan").Range("B5").Value)
    If Len(msg) > 0 Then
        If MsgBox(msg & vbLf & vbLf & "Tetap buat PDF?", vbYesNo + vbExclamation) = vbNo Then Exit Sub
    End If
    If InStr(1, CStr(ThisWorkbook.Worksheets("Laporan").Range("D6").Value), "Masih berjalan", vbTextCompare) > 0 Then
        If MsgBox("Masih ada run yang berjalan. Laporan belum final." & vbLf & vbLf & "Tetap buat PDF?", _
                  vbYesNo + vbExclamation) = vbNo Then Exit Sub
    End If

    folder = ThisWorkbook.Path
    If folder = "" Or LCase$(Left$(folder, 4)) = "http" Then folder = Environ$("USERPROFILE") & "\Documents"
    fileName = folder & Application.PathSeparator & "Laporan_Cutoff_" & Format$(repDate, "yyyy-mm-dd") & ".pdf"

    ' hide the empty rows of the three lists so the PDF has no blank table rows
    HideEmptyRows "lstTables": HideEmptyRows "lstIssues": HideEmptyRows "lstRuns"
    ThisWorkbook.Worksheets("Laporan").ExportAsFixedFormat Type:=xlTypePDF, Filename:=fileName, _
        Quality:=xlQualityStandard, IncludeDocProperties:=False, IgnorePrintAreas:=False, OpenAfterPublish:=True
    ShowAllRows
    MsgBox "Laporan disimpan:" & vbLf & fileName, vbInformation
    Exit Sub

Fail:
    Application.StatusBar = False
    ShowAllRows
    MsgBox "Gagal membuat laporan:" & vbLf & Err.Description & vbLf & vbLf & _
           "Jika ini masalah login: Data > Get Data > Data Source Settings, lalu coba lagi.", vbCritical
End Sub

Private Sub HideEmptyRows(ByVal listName As String)
    Dim r As Range
    For Each r In ThisWorkbook.Names(listName).RefersToRange.Rows
        r.EntireRow.Hidden = (CStr(r.Cells(1, 2).Value) = "")
    Next r
End Sub

Private Sub ShowAllRows()
    On Error Resume Next
    ThisWorkbook.Names("lstTables").RefersToRange.EntireRow.Hidden = False
    ThisWorkbook.Names("lstIssues").RefersToRange.EntireRow.Hidden = False
    ThisWorkbook.Names("lstRuns").RefersToRange.EntireRow.Hidden = False
End Sub
