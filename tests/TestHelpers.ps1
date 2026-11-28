<#
.SYNOPSIS
    Shared helpers for the Pester tests: synthetic ACL objects and stubs for Windows-only
    cmdlets so they can be mocked on any platform.
#>

function New-TestAce {
    <#
    .SYNOPSIS
        Builds a synthetic access control entry.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helper that creates an in-memory object.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Identity,
        [string]$Rights = 'Modify, Synchronize',
        [string]$Type = 'Allow',
        [bool]$Inherited = $false
    )
    [pscustomobject]@{
        IdentityReference = $Identity
        FileSystemRights  = $Rights
        AccessControlType = $Type
        IsInherited       = $Inherited
        InheritanceFlags  = 'ContainerInherit, ObjectInherit'
        PropagationFlags  = 'None'
    }
}

function New-TestAcl {
    <#
    .SYNOPSIS
        Builds a synthetic ACL object with the properties the scripts read.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helper that creates an in-memory object.')]
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][object[]]$Ace = @(),
        [bool]$Protected = $false,
        [string]$Owner = 'CORP\owner.example',
        [string]$Sddl = 'O:BAG:SYD:AI(A;OICI;FA;;;SY)'
    )
    [pscustomobject]@{
        Access                  = $Ace
        AreAccessRulesProtected = $Protected
        Owner                   = $Owner
        Sddl                    = $Sddl
    }
}
