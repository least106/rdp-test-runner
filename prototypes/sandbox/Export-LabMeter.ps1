# Format a copy. The sampler also needs the original numeric rows for JSON statistics.
function Export-LabMeter($Rows,[string]$Path) {
    $Rows | ForEach-Object {
        $fields=[ordered]@{}
        foreach($property in $_.PSObject.Properties){
            $value=$property.Value
            if($value -is [IFormattable]){$value=$value.ToString($null,[cultureinfo]::InvariantCulture)}
            $fields[$property.Name]=$value
        }
        [pscustomobject]$fields
    } | Export-Csv -LiteralPath $Path -NoTypeInformation -NoClobber
}
