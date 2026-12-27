#requires -Version 5.1
# Upgrade stock v0.1.0 through v0.3.13 files. Registration changes require an explicit selection.
param([Parameter(Mandatory)][string]$InstallRoot,
    [ValidateSet('Keep','Windowless','Legacy')][string]$WorkerHost='Keep',
    [switch]$NoWait,
    [ValidateRange(1,7200)][int]$QueueTimeoutSeconds=7200)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\AutoDesktop.ps1"
$root = (Get-Item -LiteralPath $InstallRoot).FullName
if ($root -notmatch '^[a-zA-Z]:\\' -or (Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) {
    throw 'Expected a trusted local runner directory.'
}
$config = Read-RdpJson "$root\runner.json"
if ($config.version -ne 1 -or $config.stateRoot -ine "$root\state") { throw 'Unexpected installation.' }
# Normalized hashes of unmodified earlier releases. New files may be absent.
$currentVersion=[version]'0.3.14.0'
$coreVersions=@($currentVersion,[version]'0.3.13.0',[version]'0.3.12.0',[version]'0.3.11.0',[version]'0.3.10.0',[version]'0.3.9.0',[version]'0.3.8.0',[version]'0.3.7.0',[version]'0.3.6.0',[version]'0.3.5.0',[version]'0.3.4.0',[version]'0.3.3.0',[version]'0.3.2.0',[version]'0.3.1.0',[version]'0.3.0.0')
$old = [ordered]@{
    'JobView.cs' = @($null)
    'ViewClient.cs' = @($null)
    'Group.ps1' = @('36FF093DE1B368DFDC805317E71914FB17E633D1496E3DDFCB63267420E93130',$null)
    'LegacyGroup.ps1' = @('446C3A16C03618329821F569FF9801624AF829AC07610E25DA6706152F532828',$null)
    'Observation.cs' = @('116CB9FD4B9D163B7E012D718F3CA762D82FEDE84D367DED642BC13475EB3B31',$null)
    'StartupObservation.cs' = @($null)
    'StartupManager.cs' = @('5E21EE650F7245481F5DE0CD90E9EC779F8624C5AEFCCBA2741AB15BCA468414',$null)
    'StartupFilter.cs' = @('131ABB85CEEAB18B22B2929E95F7A2BD5E476B154FCDC440C381452E3B91315A','2556BE873332B0DE67D1A332893CF9294C117152430667B5E454E65AA59DC54C','BEBB25325B7007004197DD1C0CEA92F10CF9BC055083251BDA7553AE8FF591C9','61E2B109B89E8128E90C07930E7DA13FCE85526EB2B5B900DB68B65585212F11','3495900574F740364786AEEEC302764C5DD2BDD3C1E55613B5D804C7CBDD80BA','249611CBE33E3E8BC5BB171058DFF2990AB45A7D0A06861FA7F5D7B20D1D4DBB','8FEEF10B39B7F02C1EB848DACA79F703C2BA6DBAB72F55F04E05A7081E370C8E','60F9E9BE87266EB1526E1F3B4AC2221CE9AC5041F2ED37E68ED2FC7109668734','0BF51ED1D0B1A4DD32C683D73B11DA70C6A413EC3232D02588D10747075AB09F','3AEDED67A37AADF8082C38884B1794D745042140D4259BD88FDF5F8A43C7A316','D0DF7BCE616C4B8BCCD884F8447037A0FB6C3996153F86DF99DA8B0A0E2749C4',$null)
    'StartupStore.cs' = @('6C4A65E61A555C6DA8DF4B1D152F50F7D26828299F67AF1A1987EEA53BE4C638',$null)
    'StartupPolicy.cs' = @('138AFCF41228479B5A6E618451D0478E7E97CED06B8D0D2E03148B115B2AEEBE',$null)
    'Restore-Startup.cmd' = @($null)
    'Set-PicPickStartup.ps1' = @('317C0958C02987F1CF8B514FA9DB0DFE08A0A149C7405740DCE3BEF5BD2109BA',$null)
    'PicPickStartup.cs' = @('F9475A470D01F332733BF52D7BA5C21465BF06BF3C96E550ACE1559BE5C7910C','5D33B28EAECF823417AF6E368AD0B1474BA0A5611A941318F1647B705C2278FC','C1619AAFDE779CE776C32E88961DA0DD9557C48F254679ACE584ECA298FF0362','6E41162E473AE69A43DDFB2AA415ABAF972A938398A24AC059C1E78D9F241D75','B4FD30FDCFD6C638492B1C70CF3FE89F5A1F9D43752AC1F3C46AFEC102F0C7E3','57FBFF76E674DCEABA78B72EDC5B261DB867DBB79444C3004CCC6B9DFD393895','5EC3EB79095DE5D9AEEEEA9B647F28DAA14D95B0E0F1F9BE854CBD5D789BDCBE','F7EBDE32055A26DD2F6947222205CE64B75DE4DDDA9C849709F74E552A34F2BB','78BE4F35DBD240EFE072236031CF36AA0585B1ED33C2FF64D560C6322861B7F3','2B9B55038C6A46C6614EA46FE4F6A6E88BCB3FF8A46F21A6FB3A3ABBC04AF013','8A75203DBA6D4B9FD2D051AA2C6AED26905298A984748FB9083EB6E9FA9B7D3A','CA7735C7CD8CF9037E27682688D5C4C299B90AD59CE87B927BF5479BC9E8A167',$null)
    'Restore-PicPickStartup.cmd' = @($null)
    'Get-StartupDiagnostics.ps1' = @('31DE83EE9446A4D0BC09041A4A6B167B154D362D65A54844AF29AA4C11524B5E',$null)
    'Set-DesktopIdle.ps1' = @($null)
    'Viewer.cs' = @('AE040116EEF1DB1D4286FCEF089F992B39E4D24F506127FEEE3DAAE5CF071AEF',$null)
    'Session.cs' = @($null)
    'Queue.cs' = @('D47F615D2DF6BDCB4E5D237550C988F9F8D3A14F83307D3EB7BE78FD4D3D16DD','70807274664294621881FCC4F6D862AF7D9726D599191C060B573DD67B31E2FD',$null)
    'Dispatch.cs' = @('C137E05A8B311D768F6AD20CB283A31EFD4C9D98B2EB73B9160C4040A5C336BC',$null)
    'ExitChoices.ps1' = @('8646D1FDA84EF650B91933A0B4D393509ECF7BFFC9976AD7A045A50B4D3A0B19','E10FF960C24A2482FF79D656BA293602C8A204A0AECF2D7364E8F8A0C216E082','A49CD900B03AD3D1830CD920824E8D9669E3E8ACFA00505D254B1735C102BF9D',$null)
    'Worker.ps1' = @($null)
    'probe\Test-Desktop.ps1' = @($null,'80E394FC2B754DAFDBB7FBFF00918A2BD3EC05ADEA413A59F029EFFC701B0525')
    'Remove-RunnerTask.ps1' = @('089864F2AFE8FF6E8FDD94C699EDFA6DE6FA3C61B7262D57022DB10EA9CC5737','36B4100562F7EE29E887EDDEEFD6FBF974D5A1FCC6224F4C54F095350C692F43')
    'ProcessActivity.cs' = @(
        $null,
        '3C4FA9E2ADEB2CC1B077CB180986BF5B71959CC1AD0EC7D3CA3B9CDDF58DC2F1',
        '34D67BA470CBFDE252C61D2A45342D515A9F562CC7B05E5975DBE3A9596791B7',
        '44CDF7CF04922AC24F1167FD2E6E8A9740AFF4B132AF691CB0AD8E315ABB718E',
        '5701B9ED93FE7E071D01A29633FAC96BEB43289D56A64D60C8DE261D38E5B014'
    )
    'Launch.cs' = @('6165BEF7DB3A7B0B93BB15005A59027F099A120BD5779593414080F0CECBD51B','0B60D021C0B1AF4B98C6599B177D21A52773258916E34C47DB9B786A999002E4','522FDFE340D769ABAC858A537B6669C2E9C9B3F0B735C859F685A94528C1CF4A','415B80167FF075620BFAFC72ADFEDC57DFC35FF90022E22300407A28440D96AC','D53D1A765B1A670C417F75B34C4673F75813DD925B38982943836585F6020233','20E55B626E05B7B9B727FE8292F1300912942F7083347173B980CA58C3EE1262','7620166A5467087C8F8B19DDA975B267DDCC735DEF5B1147A1F423C27588F3FB','2D3E0042036D6CB8E9286873E9B3BF73DA026BBB58B1307313CEF77973B1357C','DC990A2D76A99160B12CF8C6A027C66BB35AD862A145C91D3DA384635C589F70','A647C4FC572CF841400DE8D10ED7F80ED9FC2AA012C0D9A5C69BE21D604A7D83','EE9C8776D7CE78716AFC8D4CA89ED797C95AAEBAFD83EB86B9B3C6AE971EA90F','30FCC43E70805CD183963C41857A4E136F6C99ED0BB4B73B9B2D697BAE17CD87','ED7CC6B7204D603A55977E204262778A83A893388C3B688299EECA679E9D5BE3',
        '1F427A425171EFF479E05465054326E0581419C33FAA94A9B89949E1F18D0052',
        '179FFC7D63B2A785A5554854E951207A883CDB28465BAE1F126F0CDBEBF111FC',
        $null,
        'FDF1940562944D98B35514954FE518C697F1FA363CB7A6E432C45877DE7EC17E',
        '4AD930C1C22215A11E1ED35761029CFC8705B1BAF081B1332C695C4FE1F3F087',
        '9479D8C80AF2A33E80F639B74DBA8B85C172099AE59DFC072F4BEA02B78A48A3'
    )
    'ExitReview.cs' = @('873C00DB24230C282CE32AF0D8A4285E16F6B4870BA1C5DD3F52A5239FCFCD9D','F657B18F6C27B2C5F3749FC2E95E66E75E20F137A2DD0508729ADCC82FDA493A','8A41E4771AA2B96E2F33B2168608F8E1FBCAE1CEC3F51A0DFB7863AEE8BE034B','16D8AA0ED0AC19C708059AA46DF6B42B24281774909201AEA0D9ECB832324DD1','786A43F2CA2210FAB38C7700A1C74D6B3564D264B968F21BC939D99700CE875D','9E5125E6814AABF4B1EE5BF1DD15968CA0B2CE301FCC8B31B81F5BAB0E87CA20','FDFAAA6E3F150CAF2402896E1A73B7F184199F02A13C0260C4527ABBE9CD23FB','90DE49AD3288C2C04595B69C28077015A6063E7D4F678AB835FBC2A6FD10DC2B','B5578FFF2BA2CF03044075C110ABB01D242C49EE7F136333384601A360FE94D2','00D5D011EF8D6D2618B783640C2716225DF5C30D1AD62A74071D577628437C9B','5A2A0BF25BE99312682BB08BFA8553C73D68879C52A45A33B3F62ABF7CBD85FD','95999F4D5AAB020B453961B16A12869EAD6DCBA66902B87E3C9F47E181183A5B','2EBCF19C81140829E61F6D343731D10AB31256C2755FD75ACD522A5EC1BBB004',
        '46FFBB71231E4C0118E3A823B2B1BE992C73665DFC3B73FFC5AD9E09DACBD75C',
        '221FECE4DC42F1B2631854F513BC8BF765251A8793D4E596B977D3006F53AA08',
        $null,
        'DD413BD0257662139E990AAC08C3F22EBBB24A3C04F731403BABBD4DC3A30A6A',
        '4D02D4D6CA382D43E2759ACA8F1625DD8FEC5BFD81E54C529DCCD84364C77649',
        '2336240A9F23783392730FB519F68757E23583AC491904C729B1FA1FE4D3B0F8',
        'F03E97DBB89AA2F0EB828E86395CC89864CF4020857368341E0FF2BBE07F5EF7',
        'C5A28E834CB0C32FF46CEDA7D5169860BF7EDCBC99CE512CC80576922DF073C4',
        '43A7B61E5726D0FDE285ED8E5DBE2D11F88EE2261A6119C4BAD722444208FFC6',
        '4A12F19D79620C66147C5454FB1188B79249C303A6A28B4336478A3DE32005CF',
        'AB85A5E5942FAF1DA5B867CCB486B0BB28755DD39AFDC7B667E514CB821ADE42',
        '02D6E8FE1C3BD0DDA70DC5B989F476E208F0419FB94672F21812887AD4CF7585',
        '223750315B6E1769FD1AFCC112448B29E706C0EC87FC343DC3B8844E23EED4F9',
        'B99D6748E664648376C2972EAEFF26456368984CAA586050E6012C10017F7419',
        '65AB7C1A99656787631D0828DE5AC944D76D5828E6BD7F8ACA937EB7FA488CF4',
        'C68E85DC9D9DB532492377C3724EDCCC192BD2898401FA4465DB70C6B155013C',
        'FA8EF1C54356CDF8946BC5632449E99A2587D5FF5B6629BBBAD2F26DBA2363E0'
    )
    'Queue.ps1' = @('988A8583EB63A6FBB1BED12C87F57DA931B8918F3E9D2EF1D6145D30FE476915','27A7C636F721E4F9FFE17D51CAB9614494A2974D3CD7CF07D66A3D14AC360475','972286861263B16ED4B0FE348341FA811ABC199CFF2EDE96D3AD227BEFBD4411','6194043A47BB2066A48BA56DAF89F08AE363416519D1F3C742ADFBEF6D7174B8','42DF522CD49429EB48C6ED79EB79616D5366CFC3812A31328C922D105AA70C84','BB92C7357B450E9A419EF5350ACB6259B825E51B5403AD9B64C1911423104F19',
        $null,
        '0E19A505F1F1A78CA17F24584DB19C799655C2D471B12C602420123FB7781B13',
        '290A4801FD368831ED0507288E4464CCB6726794268C0D5B37EEF20E270036F7',
        'D242CB62E9394F299CB5ABEF6FBE8B7805A1A5AAEB45B0D0C6B10E7B616A4769',
        'EF93C466BDBE3574544E500EDBAEB2689D4D60948A883E226E49555075623A5D',
        '744AF0DA18957D7A2793DDDB39E2D4E420C0C655B6962446C3B5BDC2A830871A',
        'F3BCB5BAFC4C5410D05AE85D19C5F6722E3B315D06A6268D91BCECC48D20959B',
        '1B8C7EC8C9B5F1BB9EB2AD7C6DD9103000516A5BF0FD028D7719AC292CAB38F1',
        'BDED561DC944B4330AE787C8FD6F05EA0B8B2808684213019406156FA26404D3'
    )
    'Register-Project.ps1' = @(
        '8872F03E9239E7D0A80959E3B6A289076B5985BBEB38429CA3DB9CF85E487556',
        'CB55A1B55BD921BA08F344173EED56C2077361EE041E267F9A9CC378A3DC4B2C',
        '88762DFCF20DC72961D920B45134DED659737991AB0B129FA210E0700667CF7B'
    )
    'Set-AutoApproval.ps1' = @(
        $null,
        '5D02D3B1FF0F50766BB24CA25532BDE2BB65D85980B0DF435C6801AE5A5C583A',
        '9196C1E00C5054D97C38F71A96B992FC9E553AF7C4D26168B31A70F656A3958B'
    )
    'Common.ps1' = @('E24CF64071173E6B7D28FFBB01FD397D9A311A50EFCCE9A9487AA2FD458F5CC4','300C1FDA10FDE1226DE3A3FBF5B414D92E854778C75EC8E2E883A3F0DEC1FD64','3EDE160CD1F5AD32007518BDC1A7C394FD2CDC2BD0460BD446672594F37A3461','6C671904CF191286E60D1332F34251553C4BFFEE5557D8A0419CB92F692B9E76','4D5B07A49F424F0AA75B44533C6BFA8ECCF2F6EB7649A75141A8DF31257815E9','42DCC44E539D5B6AE14160705DFD9D5C212BB904719AB5CEEFFB5D624740C2D0','BF2D8A8FB214D86862AA09260A6E7356891A6CD2F878F5DB700AC97196AEC0EE','3B5330F5F8CE53944F0D36C21595F55748A29F7322F268800C5DFEF2E4171386',
        '494DA374E3694AC48D240B0FC5AA313C341E002247737E1DFB358ED5DE9C5AE1',
        'CBB455E0EB899F907F9EB99EEBCC2AB35E13BB70F8000EAD2627CC2C071CDCB6',
        'ECEDC8A30BDAD7865C081096CEB97D7F3B8830027D8928AF588DE8F21E5C0F5E',
        'FC25381834E7FCE865088CDA1B7F84147328CD798AB520CB69BC513BB202348F',
        '1679EE615C52B5D28190E246766A68BC1F91DB56153CF766C3BF45F0B481BD7B',
        '218D964EAA24368F615EA261896CC9BA33544F644D3EC9E2D4CA1F935D775C56',
        '6C73D17614BA97C95E9BDDFE0AE97B2445EBC9C0DE20786C7FE0087F8427C93D',
        'E0AECBD3B1E4E47B1F97D7E2F7F11E074B585676B068AF475EDAD772AC5FAD8D',
        'E1163DFACD8475DCC3A2C7CF5172A1127CEEC08ACDE3F0A539AE3EA00AC4A492',
        '0325307B5BA8C0D8A8886B84E7686CF6172095B45B516C949711452FFDAFEC3E',
        'DD20DB91AD7A97DF1B198E7C257BB0346F641E896797C12F4DE20F23C3C41E49',
        '24DD5CE2ED270719C96934660FC1DFAF43A6E9D9831B9471A0D4AEAB9C1B2584',
        'D0FAC3619A14189B5B469C5FF53553D983512A43C07B78DBE9408B18146A3700',
        '0CA03EA72FDBE71C587072C9459906189D3EBC79632FE48689DC6E7159DBC035',
        'BDF7CCF34DA54357499DB05B5A5C6B12C6088A429E6364015748FC26F0DD5659',
        '58C0C90AC885AC8DA68EFABA3EA2466E09046E00668D4A14B9B20D6C91ACE29E'
    )
    'JobProcess.cs' = @(
        'DC907D627A2A661278F232DB49B31A6CA66DB3BD314BB9C510C917823924F822',
        '3A66E5DF73CF9451E53B22BCAAFEAECE35D459A9A517B8FE8BC680D587E54640',
        'CECD558CB692FD20D35BCEE54BE77A330C43676C96C6765C8CDC37FA0D6C6EC2'
    )
    'Set-ConsoleStartup.ps1' = @($null,'BF1105B725CAC9A4CC35B18BD0A0AA12957DEEDFE8DDF1C1623C86FF350A91E6')
    'Restore-ConsoleStartup.cmd' = @($null,'FDA8C3674ACB221CCC2F6C643F35AEE0C81A0D511D492318770081B0713C8B4A')
    'HostMain.cs' = @('FE8B0191E04C7874DF1DC6B6679CA5E8AB19CF683F21BF890D48439F24CA5191','55D2CF45B7DCFFD9645EB254B53BE0E24AEE69D7C77EE8347792FD65B0348CB4','768BA0465EFCE3C6D83C454669A8460045712615FC701892593C6A165DBFC8C3','D081E5C5B587BCD63E0E8E664C9D329200403F59DE41737DA92854F443DB3EDB','435C58AE0C398E7CCA589BF989726F70E84DDE9A90AC3C27A552686B3BBDBBF2','D1001B36BBAD2EB5E44ADF143ECDF8F3AF7ACB6075A7B51830FCD9E9E9E461A8','732F93A6342BAEA84B062F4EB9AC18552693758B11B82026D9A87A663D30E8F7','3F7CA21382EF53023F69977603BD1AFCE72F0D1561CF806C0DB492D0310F70E5','C24F04F4EFE1F8AE10B944E2E0E846B3C0ABAB6C89FECF9503ACE56F7B432086','AA4B360A928609F6FE1766F9A770CDB21359EE9AC150A45CF21EC3844006216D','13FA595E6445CED26066F514E79417C854A23A05B33C231F7E157CA0E8F4A632','8FFC27FF5A1E959C8157573E1365F42D3D60AF2066F0FCF14094D93139391A5C','DD25344DDF2EFED6CE949A3D2C8D68F7D732FFB512C4BD111D3672B967F065CA',
        'E7C7E29DE5ABA3AFF93DFDDB9D0C0364B76BB197FD701D9276E74F532E1F66F4',
        '2728795E98B4F3403553EAD1BAA821170F0BE012F25069B89651DB228A6CB74C',
        '9E8738BD432E79108736EBA40E9C0E7B7837EE8AE47FF8FA3BBD030EAF131697',
        $null,
        '7798DD656D7C9B4F411C51DA8A3C7EB29F17919777AEB4F9E7DA72861AA68E23',
        'ED8071A70E21767D2ACFE817BE97E9F2541031F9B953991B8C26BCD78536D368',
        'FAAF0A56405DD0A3E64CE729C0D3D94961F09A580A11AC8A61804E89BD33E4E4',
        '4BF25C7E8D87F9F31E7AD9D546E75E9AB4CB8AFEC6A8C7CF731269E50A6E8941',
        '08359783F5A5C1C960B3131772673A6C1E26A8CAD53D734EA14C0879058874C6',
        'F09D3B80F41D40772E9667BA834E8188A2148928AC3BDB7BE94B05640C942914',
        'FB9D52799CD9431B86AD095570AF03B0F03BD315C51C01DB6E326B090E8B2124',
        '553E9D306C60A0184D0FB994D6A62AE984F0FDEB4DBD041933A12F7CF3CDFD17',
        '819BAA410E169541566259CFE0D53B11175A1395E7705B6B51715CBB46E50AF5',
        '9751D0C258D1D7F198ABF03E477BF7395F671F09A2D8273409F0E3A0ABBE96BC',
        'B8089B3A855BC40C03E9B4087BF613051BABC57A3C8E39E8A6A4CDE11F7A1662',
        '168DD0B4CF3B8DE394D5826A7051682BD51C445743C7CDD23B251D1873B5A659',
        'EFA8607CA2210E6410716AF2D0DAD78B4392B685668FB9D9268B679E08EEC801',
        'BC37FB7B66849004E7411817F6FE00696947416621B84B2B0F2863CC0643CFD8',
        '12C42F23F5198F78703D06E867ED41406ABDA8693EAF21524837B19E684E7DEB',
        'DA5D22D165DFB5660E7D88A6DE03766B014ABC2792A337C83ED19F19AE5E7F68',
        'AA62FA4A9D2763D1FCAC40745708982A2A895C345E5D85C69AD2B9906176BEC1',
        'F973FB88F70284FEBA1E1339291453A79EC978317B09F6BA58DB541136F85B4A',
        'ACC0AFAED3D0F53EB5891A59EDB7E2FA7890ECF895CBD54515C0F0D29AD86536',
        '5C1C6B375A48B9261FB1AE7E3ECCBE55ADF18F9E593CF8015FF8E78B44BA966D'
    )
    'DesktopHost.cs' = @('F94909837B7108708365132018BAD0DF5610C9BE9A948CF0CFC5A0D0E162CD8A','26BE872F5EF1C10C5428586D6A9B9332384ECCAEB0FC1B9851A0CE1610031B07',
        'AA2EFEB9CFA6A4C0F8BD19C9A5D3EEB99B540CB6C258DB91F72E27637E30E9C8',
        $null,
        '194F4807F3255907C5FC20DC034A58A2CD569043D617CCF4150F2FCADD52D67E',
        '552F4B951F2AF7887C77F094BD96689320A8BCFF0CA5AADD5ACE457913165C44'
    )
    'AutoDesktop.ps1' = @('6F8DD2BE77441CF2FAC75AC053EB9EDE48E9231206759C44DC679A8916817564','5A86284B37C6BFAD1B839A3FF344FFDE556F242F143540D83CC9E53F49FC375E','AAEA2C0BF36BA417AF1310CEDBFF02745673467A5F5C12ED183868130FD711DF','D36522ABF5EB921E4B79A1D29168E9B52B9F5C2E7E736BF0CED01B4EA244ED1F','8D9081580120158211E9901F8BE8549F449419BFB7802ADB6CCFA5FC80E9124C','A59EE9A7C5A1898ED8B7F2606F765515CEE1BB7D887DDB9437F1EB633542CB46','EBE25B21D2AEEF402E189535E0AF05C8A3DF4B65FF1C0ECBAD584EFF05285D12','FED93A1FEDF449F45AF2E89930FFF6C7217EA4080A065A7ED587D12E09005035','CF99EB5B29EB2D119B8DE07EF506414B691B0263CD796D5BF157AC0B18756ABE','D5849A1D87DF8B543FBF358961986F3D85769193AB8FEB4F0765AE7731CCC3E6','19E017A0A33BB9091F245B35C7BBE62969752AB4ADCB83B89511C55A0A279032','E45522F76437485831D794EE279E5B160C864C5F272074C87877A65556FE5552','D46C683C8F9F199CB800663ED050455588AD6EA02A1EC4F420225FD93F4DF6DF',
        'A6D70B26A55FDFCDD8C72F89C84674214EA2D4C8628885DFDB81FD26F339E5E7',
        'E4E38B8C7D79C19AC7095228AA86C6C6D5B4F279EE2DF29E736D7E499A538584',
        '718B429D74E7E4E97B7FFE480D3A448D4950543F2C8A7431EDAF21F49B99115C',
        $null,
        'E752FE2F5082151282E9C5D2D443BCF9AD3E1BDF9B747EB3CE457AACCB6259B8',
        'E3522561C70A7A194B15A71A6D85C1DC8C35DE3BDD16B4FEBF3059883C0700A9',
        'E31AA48EAFA94C43383FF920077EFF0E846C92D7B8D8315836235E59D8498212',
        '3DE184E389DD67C284F50163C12144DB233F0678CCBBA937FCE41BC8B5000777',
        '80167DA97B079C1B8E8A7A9AADFC3EE286125A5533066A008CDD9B2B62E02313',
        'F9B57172A6AC58410D8C54CD44B90B51B11FAAE9EE545CFA2648CD84F4A3D51B',
        '7ABC3D609F8F9EF771F80EB2468750F3AB6F78C6CAD393D4908516E494DFBA16'
    )
    'WorkerSupport.ps1' = @('FF2BCCC9CA489629E262004CA1D36FD85FBCA0833D6A747F130D86B6FF6117D3','1F6A9A4B92DB23FA78C7DDF23F1AB279EA54226C5F6229FE2519B4F47EE76466','2E1FAF3C2DE567C9BAB5A8440A777B911E2F2C1AF84CF9D0B4F5389532F3E30E','A9CFDD19F4D254685AB8A46DDC455033E574C51D83D0531D7B952E33C2ABC0DB',
        '88FD1F14A1103516288D47466CD941115ED2F34FC840021FB743EE476A0869EA',
        'C43BFF29E8E6897EAD98D74B935E7202FF2E1A8D7164F270446CD9006546D93D',
        '71A84CA49176E0FA83965C9610ABE423CF6102638301E71EA4C1F228773EA8E5',
        '317A098C29118189D641BF8A2D408FE8B944552B01BD090130BB0A0ADEC44D25',
        '749A1CEC72D5BC8AFF327ADE30BD0D6D80B1920D37BADADFB95DA57F53EC07F8',
        '51AE273ED00F58F8C19FD65C8A78147E12B1A1A6C5DC74A7151443DE1005410C',
        '8800513E04292B7DF7B96B9869C771B4588DEE6375663B59D1DB29CBB24E3ECB',
        '1887DB39A0ACA0BA7327BD3935578AA45B9D8E4AA49ED6B5088228B7DDA31C85',
        '8E0CB5EE7995AD726FCFF095E66A51A007E5904CF896690F445CBEA643A087E4',
        'EBF86A4FF79462D1C053192371E965B694C19D380C64D1C4B49463A43BEB59DF',
        'E5E8473AC1E5873C15973E574FC227928957E05801016D355563A2B3C280D9B4',
        'BD43E10FF2566680EA9124B0F4511AD91319E8330927800F2B48C4699FB1A4C5',
        '8FD431061CD2240FE41BB85A5D888D8E78F6706A389F02C2FC4E9D36AA752D34',
        '5FAC5A0BE8F61BFBCC0567509C4943D8BE8DA6E3C5A22AD29BFC9A346628B2F8',
        'A3F37F357EF9BC546DB92B6B8C62D6DF6C30D4BA64B3B75AE28A3263FB88F5DF',
        '9CB70BDC3D1534E172C0F4D9DEC0C678703E9C9E16D1109D11DD8287A42E2882',
        'B2C15146E22663F3ADE6C74D4744A41F3917259FDD8BC603884D1BD9B56750E1',
        'B94E72D289163AE37CD15B86F60E6456EDD58D13E2F7F300E452048B3903BAB2',
        'EF36B2E151C4FB8B825450737568B2FB29710D4C9FADAB968FC496B2E0868DD0',
        '6858475A2586B227798DEC6C87FB6216F57561EDBC737235ECD7EFCB3EDE242D',
        'B348CC49C5949604E692D027152CC78481BC74AD1097F9543FEE1C4DAC307899',
        'D29B2D8ECC5C17CB303C87CAA05F2EA3C436BDCC13B8DF0D5986818AEE97D0BF'
    )
    'rdp-test.ps1' = @('360A824A14B86674645DD81810ED4E77F0EC514485AAE3EC2728263DB5A3717A','5D969259DF56BFCD6EE2FB28052A36BE741E32DA73E8C824C489758B4E3F3C81','F98E82FEEBE784BFB71BCBAD76FCAC9900EF4959042C8F01E31F8521ADA0BECA','0E89C6A394AA4FC23B2B2A36A0B607ADC3E0168409DAF505AEB2A307B9B7071C','2B5274697F30555294A9B5EAB9AA0560D16E56F04893343D50C9A8C8BC014684','3BBB7FEAFD0A40B396BF039E4E1A1551511F365856782333C4F8650237D1536B','E3287323B4B667617916A364219D1CE164E753E86AAE067B0A48384AAECDF6E9','D8F30084BA2B718E74BD6DE0471A3261ECB913BB916B4D82AA6820E496606416',
        'C26FD7CBC8BC7921CBC1D2C755F1D61979718F0971D95DB3927FD439FD8502AA',
        '2FC04DADD666CA54C1C86446FF9C4FC669B48E81F19BBB8FDC0C37DF6995025D',
        '017F550A468FFB1C8835470C56276B14023A62A6BB3D6FC37D0ACFEB7AFF6826',
        '64700B1049B7B86D3B17EE0D3244308083ED067BACDE47E4CAE6D103DD630537',
        'EB8EEA875893FAD2B6862CB5B812F822AA98947BFC358851D1EC26D91FCC866A',
        '319FE3DAEBAFA838BCD60E2C31CEFECFC60DCE34F7AB404E19F6F915C4606818',
        '072CD4789F9EE900E7B3537EE9642312ED45AC98164AE483F9E1490699C26B77',
        '19ED4CBD995CA03F78081D533D8530DE7FC7EE725B1400890A4208B891DE38AC',
        '9CA71E804DC9D550F2EB5F56E06F39D304CBF2D3564FD86C97577C244FCC2CD7',
        'AAAFEDE6B6A2B778D26A7D858B9923898BE2531BBCF259EE099CA3F6C3B785A9',
        'D6B3DFD56983F97C639CC251D30E7325F984C0558710BDA35F5214174AEDBF7C',
        'A982E8123A7EDFD4D3530EB112F07A3CA04D30BF04DBF2C8FCAB41A65AC94381',
        '59C799867927FBBA1E5ED809CCA189315C9BF24DDA3598CAB38AD54C3EA7E16C',
        '8673D5A07A6B36E4D084BD629B4AEF1541837421B3D5A3E9F0256F15481D4652',
        '233C983024208A4BF5C6A59656FDFADBC6C71AC49171E0BF8E05B24BFF2A1BD1',
        'D9F568C40D1C003EDF9C37ED5BD9AFC46253D0388EC3F291658FE369F45A4756',
        '2CC8DF03B438A1A5E72293A672B26D7F952BE56130CA9B32F6CD6E8253EF9544',
        '83C5FCC9403CB6645B20052F879E966415B99A4416A6B6DF2D7AEF4C5E29843D',
        '30457894AF1680137060EEDB850A2020848083E7192B53DFC1F7EB09FB612BA4',
        '28400F5837D944CC6C28CF429F9EE8DCCB47FF7AEDD183E30760AA5A45EDDAB2'
    )
    'Session.ps1' = @('85BB7D59A7AB1CF226B1334A8660C08939553B9C4BE2A2112E4188822C706DC3','C484233AA418248012FE0BBF268B3192905B8E245AB0ADC61725AC9BC66829BF','162CEA143DF4D5166509BF96B2FDCBFD005854BF9CB8CBD471233955C2C9F420','9FA7B50782572D065F7C6826B2AD1B384E536B33918E4F89DC496F338B1D442E','099E8FC0616BA1EF2E2361B9E7C79E69571840DEC61304E3B85DE49143F9C560','D1AEDE78E604C6641CF05962AA95C3C93C6E133E086D995027ABAAF15DA8A0AA','08E00B4B0413166DC90A8183B58497BABC91B639BBE07C303D4E0C3A48753174','C97BEBDEC250714280B54B033AB1A3AAD932451F67F1ADEE46CFE340EB0F49BC','002C5B7D408ADE866073B12B4E71A68C479635597593CBA8F9040D89679A1A76','C13B5DB6DD681160D99E58CBE8029C164F3F1EC4D63F6F5B58D991CF7B575FB1','60C493429E9ED2153E81F527B53EADBA75A0BDC8678FE468D2E5F9BD81CEBF4C','711172408887BFD8107B1E42382A069E2FFE5416B2CABC3513ABE52B143E7F99','CE8FDD54F38007F50B54929320C45E2AC65236756E4C9F545FEF6FECDA4DE6D6',
        '9BF3AA66C2218AF3FF56A427EE70036FC5092273AE233D5F2F505CE12248C71A',
        '2C83A391B1F96D76B1CCB8DB19AAD11002F1310EB5270A352C1FDB0C1A142A47',
        '9C84C3C7145FBDA1E5CE70C41AF373A3D19B579013FADB24E7CCF2C273006F04',
        '6F3C7578930C9777F5DE008DE024354BAF412876B643851A42F834C99A9A6F15',
        'F6E8243909F591EB799EC94A4BA7F379A7D0D0800325D9C00AEA9DFEA2BE5231',
        'B77BCE23FAA2FAA48E9F161A247C6A5418885F0EA1BEEB93E03BA19B2D1718E2',
        'F896E176E811B4C5ED344E145669C139A8BC96A8DD5D87AAA301F8C6D383EBE6',
        'E7A447B272ED1915DEE8167234685A152C851FE8AD804FF98E52270D72EBCA35'
    )
}
if (Compare-Object @(Get-RdpRunnerFiles) @($old.Keys) -CaseSensitive) {
    throw 'Upgrade history does not cover the installed file list.'
}
function Get-NormalizedHash([string]$Path) {
    $text = [IO.File]::ReadAllText($Path).Replace("`r`n","`n")
    $hash = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-','') }
    finally { $hash.Dispose() }
}
function Test-StockBinaryVersion([version]$Version,[int]$MinimumBuild) {
    if ($Version -in $coreVersions) { return $true }
    $Version.Major -eq 0 -and $Version.Minor -eq 2 -and $Version.Build -ge $MinimumBuild -and
        $Version.Revision -eq 0 -and $Version -le [version]'0.2.21.0'
}
function Set-WorkerHost {
    if ($WorkerHost -eq 'Keep') { return }
    $current = Get-RdpTask $config $root
    if (Test-RdpTaskBusy $current) { throw 'The worker became busy. Retry the action switch when idle.' }
    $definition = $current.Definition
    $action = $definition.Actions.Item(1)
    $path = if ($WorkerHost -eq 'Windowless') { Join-Path $root 'RdpDesktop.exe' } else { Get-RdpLegacyPowerShell }
    if ($action.Path -ieq $path) { return }
    $rights = $current.GetSecurityDescriptor(4)
    $action.Path = $path
    $action.Arguments = if ($WorkerHost -eq 'Windowless') { '--worker "$(Arg0)"' } else { Get-RdpActionArguments $root }
    # TASK_UPDATE | TASK_DONT_ADD_PRINCIPAL_ACE | TASK_IGNORE_REGISTRATION_TRIGGERS
    $null = $service.GetFolder('\').RegisterTaskDefinition($config.taskName,$definition,52,$config.targetSid,$null,3,$rights)
    $verified = Get-RdpTask $config $root
    if ($verified.Definition.Actions.Item(1).Path -ine $path -or $verified.GetSecurityDescriptor(4) -cne $rights) {
        throw 'Check the scheduled action and permissions after updating.'
    }
    [Console]::Error.WriteLine("Worker host: $WorkerHost")
}
# The update process runs from the new package, never from a queued command
# line or the files it replaces. No background service or extra worker task.
function Get-UpdateHash([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Assert-UpdateDirectory([string]$Path) {
    [void][IO.Directory]::CreateDirectory($Path)
    if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) {
        throw "Linked update directory: $Path"
    }
}

function Test-UpdatedRunner {
    foreach ($name in $old.Keys) {
        if ((Get-NormalizedHash "$root\$name") -cne (Get-NormalizedHash "$PSScriptRoot\$name")) {
            throw "Self-check source mismatch: $name"
        }
    }
    foreach ($name in $images) {
        $assembly=[Reflection.AssemblyName]::GetAssemblyName("$root\$name")
        if ($assembly.Version -ne $currentVersion -or
            $assembly.Name -cne [IO.Path]::GetFileNameWithoutExtension($name)) {
            throw "Self-check assembly mismatch: $name"
        }
    }
    if ((Get-UpdateHash "$root\runner.json") -cne $configHash) { throw 'Installation settings changed.' }
    # Load the installed scripts and DLL in a fresh process. The updater has
    # its own in-memory copy of the queue types and cannot validate a reload.
    $json=& (Get-RdpPowerShell) -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$root\rdp-test.ps1" selfcheck
    if ($LASTEXITCODE -ne 0) { throw 'Installed CLI failed its offline self-check.' }
    $check=ConvertFrom-RdpJson ($json -join ' ')
    if ($check.state -cne 'verified' -or $check.version -cne $currentVersion.ToString()) {
        throw 'Installed CLI reported a different core version.'
    }
    $result.selfCheck=$true
}

function Save-UpdateBackup {
    $hashes=[ordered]@{}
    Assert-UpdateDirectory $saved
    Assert-UpdateDirectory "$saved\probe"
    foreach ($name in @($old.Keys)+$images) {
        $path=Join-Path $root $name
        $hashes[$name]=$null
        if (![IO.File]::Exists($path)) { continue }
        if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw "Linked file: $name" }
        $hashes[$name]=Get-UpdateHash $path
        [IO.File]::Copy($path,"$saved\$name")
        if ((Get-UpdateHash "$saved\$name") -cne $hashes[$name]) { throw "Backup mismatch: $name" }
    }
    Write-RdpJson "$directory\backup.json" @{id=$result.id;files=$hashes;configuration=$configHash}
    $result.backup=$saved
    return $hashes
}

function Restore-UpdateBackup($Installed,$Hashes) {
    $failed=@()
    for ($i=$Installed.Count-1; $i -ge 0; $i--) {
        $name=$Installed[$i]
        try {
            if ($Hashes[$name]) {
                $copy="$stage\$name"
                [IO.File]::Copy("$saved\$name",$copy)
                if ((Get-UpdateHash $copy) -cne $Hashes[$name]) { throw 'Invalid backup.' }
                [IO.File]::Replace($copy,"$root\$name",[System.Management.Automation.Language.NullString]::Value)
                if ((Get-UpdateHash "$root\$name") -cne $Hashes[$name]) { throw 'Verification failed.' }
            } else { [IO.File]::Delete("$root\$name") }
        } catch { $failed+=$name }
    }
    if ($failed.Count) {
        $result.state='rollbackFailed'
        $result.failedFiles=$failed
        if ([IO.Directory]::Exists($inbox) -and !(Test-RdpQueuePaused $inbox)) {
            Write-RdpJson "$inbox\queue.pause.json" @{id=$result.id;reason='rollbackFailed'}
        }
        throw "Incomplete rollback: $failed. Check $saved before resuming."
    }
    $result.state='rolledBack'
    $result.rolledBack=$true
}

function Enter-UpdateLease([string]$Path) {
    $watch=[Diagnostics.Stopwatch]::StartNew()
    do {
        try { return [IO.File]::Open($Path,'Open','Read','None') }
        catch [IO.IOException] {
            if (($_.Exception.HResult -band 65535) -notin 32,33 -or $NoWait) { throw }
            Start-Sleep -Milliseconds 50
        }
    } while ($watch.ElapsedMilliseconds -lt 2000)
    throw 'Another dispatcher still holds the shared desktop lock.'
}

function Invoke-RunnerUpdate {
    $gate=Enter-RdpLifecycle
    $lease=$null
    try {
        if ((Get-UpdateHash "$root\runner.json") -cne $configHash) { throw 'Configuration changed while waiting.' }

        $service = New-Object -ComObject Schedule.Service
        $service.Connect()
        $task = $service.GetFolder('\').GetTask($config.taskName)
        if ($task.Definition.Actions.Item(1).WorkingDirectory -ine $root -or (Test-RdpTaskBusy $task)) {
            throw 'Check the task path and wait for active jobs before updating.'
        }
        if (Test-RdpUpdateViewer $config $identity) { throw 'Wait for the managed desktop to release before updating.' }
        if ($slot) {
            $task=Get-RdpTask $config $root
            $turns=@(Get-RdpTurns $config $identity $inbox)
            if (!$turns.Count -or $turns[0].id -cne $slot.id -or !$turns[0].queueTicket.Local -or
                !(Test-RdpUpdateTurn $turns[0]) -or (Test-RdpQueuePaused $inbox)) {
                throw 'Update no longer owns the queue head.'
            }
        } elseif ([IO.Directory]::Exists($inbox) -and
            ((Test-RdpQueuePaused $inbox) -or @(Get-RdpTurns $config $identity $inbox).Count)) {
            throw 'Wait for the queue to drain before upgrading.'
        }
        # The queue probe is advisory. Hold the real shared file exclusively
        # across backup, activation, self-check and any rollback.
        if ($config.sharedLockFile) {
            $lease=Enter-UpdateLease $config.sharedLockFile
        }
        $probeDir=Join-Path $root 'probe'
        if ((Test-Path -LiteralPath $probeDir) -and (![IO.Directory]::Exists($probeDir) -or
            ((Get-Item -LiteralPath $probeDir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            throw 'Expected an unlinked probe directory.'
        }
        $changes = @(foreach ($name in $old.Keys) {
            $path = Join-Path $root $name
            $expected = Get-NormalizedHash "$PSScriptRoot\$name"
            $current = $null
            if (Test-Path -LiteralPath $path) {
                if ((Get-Item -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Link rejected: $name" }
                $current = Get-NormalizedHash $path
                if ($current -eq $expected) { continue }
            }
            if ($old[$name] -notcontains $current) { throw "Missing or modified file: $name. No files updated." }
            $name
        })
        if ($WorkerHost -ne 'Keep') { $null = Get-RdpTask $config $root }
        $binary = Join-Path $root 'RdpDesktop.exe'
        $review = Join-Path $root 'RdpCleanup.exe'
        if (Test-Path -LiteralPath $review) {
            if (((Get-Item -LiteralPath $review).Attributes -band [IO.FileAttributes]::ReparsePoint) -or

                !(Test-StockBinaryVersion ([Reflection.AssemblyName]::GetAssemblyName($review).Version) 8) -or
                ![IO.File]::Exists("$root\ExitReview.cs")) { throw 'Unexpected exit review helper. No files updated.' }
        }
        $core = Join-Path $root 'RdpCore.dll'
        $hasCore = Test-Path -LiteralPath $core
        if ($hasCore -and (((Get-Item -LiteralPath $core -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            [Reflection.AssemblyName]::GetAssemblyName($core).Version -notin $coreVersions -or
            [Reflection.AssemblyName]::GetAssemblyName($core).Name -cne 'RdpCore')) {
            throw 'Unexpected existing RdpCore.dll. No files updated.'
        }
        $upgrade = Test-Path -LiteralPath $binary
        $startupCurrent=$true
        $startupVersions=@($coreVersions | Where-Object { $_ -ge [version]'0.3.3.0' })
        foreach ($tool in 'StartupManager','StartupFilter') {
            $file=Join-Path $root "$tool.exe"
            if (![IO.File]::Exists($file)) { $startupCurrent=$false; continue }
            if ((Get-Item -LiteralPath $file -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Unexpected link for $tool."
            }
            $assembly=[Reflection.AssemblyName]::GetAssemblyName($file)
            if ($assembly.Version -ne $currentVersion) { $startupCurrent=$false }
            if ($assembly.Name -cne $tool -or $assembly.Version -notin $startupVersions -or
                ![IO.File]::Exists("$root\$tool.cs")) { throw "Unexpected existing $tool.exe." }
        }
        if ($upgrade) {
            if ((Get-Item -LiteralPath $binary).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Linked desktop host. No files updated.'
            }
            $version = [Reflection.AssemblyName]::GetAssemblyName($binary).Version
            if ($startupCurrent -and $hasCore -and [Reflection.AssemblyName]::GetAssemblyName($core).Version -eq $currentVersion -and !$changes.Count -and $version -eq $currentVersion -and [IO.File]::Exists($review) -and
                [Reflection.AssemblyName]::GetAssemblyName($review).Version -eq $currentVersion) {
                Test-UpdatedRunner
                $result.state='unchanged'
                return
            }
            if (!(Test-StockBinaryVersion $version 1) -or !(Test-Path -LiteralPath (Join-Path $root 'HostMain.cs'))) {
                throw 'Unexpected existing RdpDesktop.exe. Check the installation. No files updated.'
            }
        }
        # Stage every file in the protected installation directory. A locked image
        # or failed copy must not leave a mixed set of scripts and assemblies.
        $stage=Join-Path $root ('upgrade-'+[guid]::NewGuid().ToString('N'))
        $saved=Join-Path $directory 'backup'
        $installed=[Collections.Generic.List[string]]::new()
        # Switch the version-checking loader directly before its matching DLL.
        $files=@($changes | Where-Object { $_ -ne 'Session.ps1' })
        if ($changes -contains 'Session.ps1') { $files+='Session.ps1' }
        $files+=$images
        try {
            Assert-UpdateDirectory "$stage\probe"
            New-RdpCoreBinary "$stage\RdpCore.dll"
            New-RdpDesktopBinary "$stage\RdpDesktop.exe"
            New-RdpDesktopBinary "$stage\RdpCleanup.exe" -ExitReview
            New-RdpStartupTools $stage
            foreach ($name in $changes) { [IO.File]::Copy("$PSScriptRoot\$name","$stage\$name") }
            foreach ($name in $package.Keys) {
                if ($package[$name] -cne (Get-UpdateHash "$PSScriptRoot\$name")) { throw "Package changed while staging: $name" }
            }
            $hashes=Save-UpdateBackup
            if (![IO.Directory]::Exists($probeDir)) { $null=[IO.Directory]::CreateDirectory($probeDir) }
            if (Test-RdpTaskBusy $task) { throw 'Worker became busy before upgrade.' }
            foreach ($name in $files) {
                $path=Join-Path $root $name
                if ($hashes[$name]) {
                    if ((Get-UpdateHash $path) -cne $hashes[$name]) { throw "Changed during upgrade: $name" }
                    [IO.File]::Replace("$stage\$name",$path,[System.Management.Automation.Language.NullString]::Value)
                } else { [IO.File]::Move("$stage\$name",$path) }
                $installed.Add($name)
            }
            Test-UpdatedRunner
            $result.state='updated'
            $result.changed=$changes.Count
        } catch {
            $cause=$_.Exception.Message
            if ($installed.Count) {
                try { Restore-UpdateBackup $installed $hashes }
                catch { throw "Upgrade failed ($cause). $($_.Exception.Message)" }
            }
            throw
        } finally {
            foreach ($name in $files) {
                if ([IO.File]::Exists("$stage\$name")) { [IO.File]::Delete("$stage\$name") }
            }
            if ([IO.Directory]::Exists("$stage\probe")) { [IO.Directory]::Delete("$stage\probe") }
            if ([IO.Directory]::Exists($stage)) { [IO.Directory]::Delete($stage) }
        }
    } finally {
        if ($lease) { $lease.Dispose() }
        Exit-RdpLifecycle $gate
    }
}

. "$PSScriptRoot\Session.ps1"
. "$PSScriptRoot\Queue.ps1"
$images=@('RdpCore.dll','RdpCleanup.exe','RdpDesktop.exe','StartupFilter.exe','StartupManager.exe')
$identity=Get-RdpExecutionIdentity
$inbox="$root\state\inbox\$($identity.UserSid)"
$configHash=Get-UpdateHash "$root\runner.json"
$slot=$null
$id=[guid]::NewGuid().ToString('N')
$directory="$root\state\updates\$id"
foreach ($folder in "$root\state","$root\state\updates",$directory) { Assert-UpdateDirectory $folder }
$result=[ordered]@{id=$id;mode='update';version=$currentVersion.ToString(3);submitterSid=$identity.UserSid
    state='failed';exitCode=1;queuedAt=[DateTimeOffset]::UtcNow.ToString('o');startedAt=$null;finishedAt=$null
    selfCheck=$false;rolledBack=$false;backup=$null}
[Console]::Error.WriteLine("Update $id -> $directory")
try {
    $package=@{}
    foreach ($name in $old.Keys) { $package[$name]=Get-UpdateHash "$PSScriptRoot\$name" }
    # Only installations with a shared FIFO and a registered, limited
    # submitter can queue. Older installations retain the idle-only checks.
    if (!$NoWait -and $config.submitterSids -contains $identity.UserSid -and
        [IO.Directory]::Exists($inbox) -and [IO.File]::Exists("$root\RdpCore.dll")) {
        $slot=Enter-RdpLocalTurn $config $identity $id refresh rdp-test-runner update -UpdateRoot $root -TimeoutSeconds $QueueTimeoutSeconds
        $result.queuedAt=$slot.queuedAt
        $result.sequence=$slot.sequence
    }
    $result.startedAt=[DateTimeOffset]::UtcNow.ToString('o')
    foreach ($name in $package.Keys) {
        if ($package[$name] -cne (Get-UpdateHash "$PSScriptRoot\$name")) {
            throw "Package changed while queued: $name"
        }
    }
    Invoke-RunnerUpdate
    # Registration is a separate, explicit operation. Never undo a verified
    # installation if an operator-requested action change cannot be verified.
    if ($WorkerHost -ne 'Keep') {
        $actionGate=Enter-RdpLifecycle
        try {
            $service = New-Object -ComObject Schedule.Service
            $service.Connect()
            Set-WorkerHost
        } catch { $result.state='hostChangeFailed'; throw }
        finally { Exit-RdpLifecycle $actionGate }
    }
    $result.exitCode=0
} catch {
    $result.error=$_.Exception.Message
    if ($result.state -ceq 'failed' -and $_.Exception.GetBaseException() -is [TimeoutException]) { $result.exitCode=124; $result.state='timedOut' }
    throw
} finally {
    $result.finishedAt=[DateTimeOffset]::UtcNow.ToString('o')
    try { Write-RdpJson "$directory\result.json" $result }
    finally { if ($slot) { Exit-RdpLocalTurn $slot } }
}
ConvertTo-Json -InputObject $result -Depth 4
